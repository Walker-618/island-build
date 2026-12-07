import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lanchat/app_theme.dart';
import 'package:lanchat/conversation_dialog.dart';
import 'package:lanchat/desktop_shell.dart';
import 'package:lanchat/local_settings.dart';
import 'package:lanchat/main.dart';
import 'package:flutter_linkify/flutter_linkify.dart';
import 'package:lanchat_sync_core/lanchat_sync_core.dart';
import 'package:file_picker/file_picker.dart';
// The platform interface is used only to replace native file dialogs in tests.
// ignore: implementation_imports
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';

Finder messageText(String text) => find.byWidgetPredicate(
  (widget) => widget is Text && widget.data == text && widget.key is ValueKey<String> || widget is SelectableLinkify && widget.text == text,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late LocalVault vault;
  setUpAll(() async {
    if (Platform.isWindows && Platform.environment['LANCHAT_PREVIEWS'] == '1') {
      final loader = FontLoader('Microsoft YaHei');
      loader.addFont(Future.value(ByteData.sublistView(await File('C:/Windows/Fonts/msyh.ttc').readAsBytes())));
      await loader.load();
      final iconLoader = FontLoader('MaterialIcons');
      final root = Directory.current.parent.parent.path;
      iconLoader.addFont(
        Future.value(
          ByteData.sublistView(
            await File(
              '$root/upstream/localsend/support/submodules/flutter/bin/cache/artifacts/material_fonts/materialicons-regular.otf',
            ).readAsBytes(),
          ),
        ),
      );
      await iconLoader.load();
    }
    directory = await Directory.systemTemp.createTemp('lanchat-widget-test-');
    vault = await LocalVault.create(File('${directory.path}/history.vault'), 'widget-test-password-2026', {
      'rooms': [
        {
          'id': 'personal',
          'name': '私人记录',
          'messages': [
            {'id': 1, 'kind': 'text', 'text': 'private fixture', 'time': '2026-11-07T12:00:00'},
          ],
        },
        {'id': 'work', 'name': '工作记录', 'messages': <Object?>[]},
      ],
      'nextSequence': 2,
      'devices': [
        {'id': 'office', 'name': '办公室电脑', 'paired': true},
      ],
    });
  });
  tearDownAll(() async {
    await vault.close();
    await directory.delete(recursive: true);
  });

  testWidgets('production session refresh preserves the composer and encrypted identity', (tester) async {
    tester.view.physicalSize = const Size(1200, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    late LocalVault isolated;
    late DeviceSession session;
    var sessionLocked = false;
    final privacy = PrivacyNavigatorObserver();
    addTearDown(() {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });
    await tester.runAsync(() async {
      isolated = await LocalVault.create(File('${directory.path}/network-ui.vault'), 'network-ui-test-password', {
        'rooms': [
          {'id': 'common', 'name': '测试会话', 'messages': <Object?>[]},
        ],
      });
      session = await DeviceSession.open(isolated, '测试电脑', bindAddress: InternetAddress.loopbackIPv4, port: 0, allowLoopback: true, autoSync: false);
    });
    addTearDown(() async {
      await session.close();
      await isolated.close();
    });
    await tester.pumpWidget(
      MaterialApp(
        navigatorObservers: [privacy],
        theme: chatTheme(),
        home: ChatWorkspace(
          vault: isolated,
          session: session,
          dismissOverlays: privacy.dismissOverlays,
          onLock: () async {
            sessionLocked = true;
          },
        ),
      ),
    );
    await tester.runAsync(() => tester.enterText(find.byKey(const ValueKey('composer')), '正在编辑的文字'));
    final room = session.document.rooms.single['id'] as String;
    await tester.runAsync(() => session.mutate((latest) => latest.send(room, {'kind': 'text', 'text': '新的记录'})));
    await tester.pump();
    expect(messageText('新的记录'), findsOneWidget);
    expect(tester.widget<TextField>(find.byKey(const ValueKey('composer'))).controller!.text, '正在编辑的文字');
    await tester.runAsync(() async {
      await tester.tap(find.text('发送'));
      for (var i = 0; i < 100 && session.document.messages(room).length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await tester.pumpAndSettle();
    expect(session.document.messages(room), hasLength(2));
    expect(messageText('正在编辑的文字'), findsOneWidget);
    expect(((isolated.snapshot['network'] as Map)['identity'] as Map)['publicKey'], isNotEmpty);
    await tester.tap(find.byTooltip('设备'));
    await tester.pumpAndSettle();
    expect(find.text('设备与连接'), findsOneWidget);
    expect(find.text('测试电脑'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.runAsync(() async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      for (var i = 0; i < 100 && !sessionLocked; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(sessionLocked, isTrue);
    expect(find.text('设备与连接'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      await session.close();
      await isolated.close();
    });
  });

  testWidgets('a newly received message scrolls the active Windows conversation to the end', (tester) async {
    tester.view.physicalSize = const Size(1200, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    late LocalVault local;
    late DeviceSession session;
    await tester.runAsync(() async {
      local = await LocalVault.create(File('${directory.path}/scroll.vault'), 'scroll-test-password', {'rooms': []});
      session = await DeviceSession.open(local, 'Windows', bindAddress: InternetAddress.loopbackIPv4, port: 0, allowLoopback: true, autoSync: false);
      await session.mutate((doc) => doc.addRoom('滚动测试'));
      await session.mutate((doc) {
        var next = doc;
        for (var i = 0; i < 45; i++) {
          next = next.send(doc.rooms.single['id'] as String, {'kind': 'text', 'text': '较早消息 $i'});
        }
        return next;
      });
    });
    addTearDown(() async {
      await session.close();
      await local.close();
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: chatTheme(),
        home: ChatWorkspace(vault: local, session: session, onLock: () async {}),
      ),
    );
    await tester.pumpAndSettle();
    final timeline = find.byKey(const ValueKey('chat-timeline'));
    await tester.drag(timeline, const Offset(0, 800));
    await tester.pumpAndSettle();
    await tester.runAsync(() => session.mutate((doc) => doc.send(doc.rooms.single['id'] as String, {'kind': 'text', 'text': '刚收到的末尾消息'})));
    await tester.pumpAndSettle();
    expect(messageText('刚收到的末尾消息'), findsOneWidget);
    final list = tester.widget<ListView>(find.descendant(of: timeline, matching: find.byType(ListView)));
    expect(list.controller!.offset, list.controller!.position.minScrollExtent);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('window selection and history search do not mix private records', (tester) async {
    tester.view.physicalSize = const Size(1200, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: chatTheme(),
        home: ChatWorkspace(vault: vault, onLock: () async {}),
      ),
    );
    expect(messageText('private fixture'), findsOneWidget);
    if (Platform.environment['LANCHAT_PREVIEWS'] == '1') {
      await expectLater(find.byType(Scaffold), matchesGoldenFile(Uri.file('${Directory.current.parent.parent.path}/docs/ui-v1-desktop.png')));
    }
    await tester.enterText(find.byType(TextField).first, 'missing');
    await tester.pump();
    expect(messageText('private fixture'), findsNothing);
    await tester.enterText(find.byType(TextField).first, 'private');
    await tester.pump();
    expect(messageText('private fixture'), findsOneWidget);
    await tester.tap(find.text('工作记录'));
    await tester.pump();
    expect(messageText('private fixture'), findsNothing);
    expect(find.text('仅当前设备'), findsOneWidget);
    expect(find.text('本机试用版'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('sending text updates the timeline only after persistence succeeds', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: chatTheme(),
        home: ChatWorkspace(vault: vault, onLock: () async {}),
      ),
    );
    await tester.enterText(find.byType(TextField).last, 'new local message');
    // Keep real file I/O and its completion chain outside the fake clock.
    await tester.runAsync(() async {
      await tester.tap(find.text('发送'));
      for (var i = 0; i < 100; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        final rooms = vault.snapshot['rooms'] as List<dynamic>;
        if (((rooms.first as Map<String, dynamic>)['messages'] as List<dynamic>).length == 2) break;
      }
    });
    await tester.pumpAndSettle();
    expect(messageText('new local message'), findsOneWidget);
    final rooms = vault.snapshot['rooms'] as List<dynamic>;
    expect((rooms.first as Map<String, dynamic>)['messages'], hasLength(2));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('right click deletes content and persists an all-device tombstone', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: chatTheme(),
        home: ChatWorkspace(vault: vault, onLock: () async {}),
      ),
    );
    await tester.runAsync(() async {
      await tester.tapAt(tester.getCenter(messageText('private fixture')), buttons: kSecondaryMouseButton);
    });
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.text('删除'));
    });
    await tester.pumpAndSettle();
    expect(find.text('删除这条消息？'), findsOneWidget);
    await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      for (var i = 0; i < 100; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        if ((vault.snapshot['deletions'] as List<dynamic>?)?.isNotEmpty ?? false) break;
      }
    });
    await tester.pumpAndSettle();
    expect(messageText('private fixture'), findsNothing);
    expect(vault.snapshot['deletions'], hasLength(1));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('phone respects the notch and has tabs with a compact keyboard-dismissing chat', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 59, bottom: 34);
    tester.view.viewPadding = const FakeViewPadding(top: 59, bottom: 34);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPadding);
    addTearDown(tester.view.resetViewPadding);
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpWidget(MaterialApp(theme: chatTheme(), home: const VaultGate()));
    expect(tester.getTopLeft(find.text('Island')).dy, greaterThanOrEqualTo(59));
    expect(tester.getTopLeft(find.byTooltip('设置')).dy, greaterThanOrEqualTo(59));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(
      MaterialApp(
        theme: chatTheme(),
        home: ChatWorkspace(vault: vault, onLock: () async {}),
      ),
    );
    final navigation = find.byType(NavigationBar);
    Finder tab(String label) => find.descendant(of: navigation, matching: find.text(label));
    expect(navigation, findsOneWidget);
    await tester.tap(tab('发现'));
    await tester.pumpAndSettle();
    expect(find.text('局域网服务暂不可用'), findsOneWidget);
    await tester.tap(tab('设置'));
    await tester.pumpAndSettle();
    expect(find.text('锁定应用'), findsOneWidget);
    await tester.tap(tab('Chat'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('私人记录'));
    await tester.pumpAndSettle();
    final composer = find.byKey(const ValueKey('composer'));
    expect(composer, findsOneWidget);
    expect(navigation, findsNothing);
    expect(find.text('发送'), findsOneWidget);
    expect(tester.getSize(find.byKey(const ValueKey('compose-bar'))).height, lessThan(70));
    await tester.showKeyboard(composer);
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pump();
    expect(tester.widget<TextField>(composer).focusNode!.hasFocus, isTrue);
    await tester.tap(find.byKey(const ValueKey('chat-timeline')));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(composer).focusNode!.hasFocus, isFalse);
    tester.view.resetViewInsets();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    if (Platform.environment['LANCHAT_PREVIEWS'] == '1') {
      await expectLater(find.byType(Scaffold), matchesGoldenFile(Uri.file('${Directory.current.parent.parent.path}/docs/ui-v1-phone.png')));
    }
    final timeline = tester.getRect(find.byKey(const ValueKey('chat-timeline')));
    final blank = Offset(timeline.left + 30, timeline.bottom - 30);
    await tester.dragFrom(blank, const Offset(0, -120));
    await tester.pumpAndSettle();
    expect(composer, findsOneWidget);
    await tester.dragFrom(blank, const Offset(150, 0));
    await tester.pumpAndSettle();
    expect(composer, findsNothing);
    expect(navigation, findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('attachments stay in the composer, room drafts stay separate, and one send creates one album', (tester) async {
    final bytes = await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      canvas.drawRect(const Rect.fromLTWH(0, 0, 30, 20), ui.Paint()..color = const Color(0xff24a77b));
      final picture = recorder.endRecording();
      final image = await picture.toImage(30, 20);
      final data = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
      image.dispose();
      picture.dispose();
      return data;
    });
    final originalPicker = FilePickerPlatform.instance;
    final picker = _BatchPicker(bytes!);
    FilePickerPlatform.instance = picker;
    addTearDown(() => FilePickerPlatform.instance = originalPicker);
    await tester.pumpWidget(
      MaterialApp(
        theme: chatTheme(),
        home: ChatWorkspace(vault: vault, onLock: () async {}),
      ),
    );
    final before = (((vault.snapshot['rooms'] as List<dynamic>).first as Map<String, dynamic>)['messages'] as List<dynamic>).length;
    await tester.runAsync(() async {
      await tester.tap(find.byTooltip('添加图片'));
      for (var i = 0; i < 100; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        if (((vault.snapshot['drafts'] as Map<String, dynamic>?)?['personal']?['attachments'] as List<dynamic>?)?.length == 2) break;
      }
    });
    await tester.pumpAndSettle();
    expect(picker.multiple, isTrue);
    expect(picker.type, FileType.media);
    expect(find.byKey(const ValueKey('pending-attachments')), findsOneWidget);
    expect((((vault.snapshot['rooms'] as List<dynamic>).first as Map<String, dynamic>)['messages'] as List<dynamic>), hasLength(before));
    expect((vault.snapshot['drafts'] as Map<String, dynamic>)['personal']['attachments'], hasLength(2));
    await tester.runAsync(() async {
      await tester.enterText(find.byKey(const ValueKey('composer')), '批量图片说明');
    });
    await tester.tap(find.text('工作记录'));
    await tester.pump();
    expect(find.byKey(const ValueKey('pending-attachments')), findsNothing);
    await tester.tap(find.text('私人记录'));
    await tester.pump();
    expect(find.byKey(const ValueKey('pending-attachments')), findsOneWidget);
    expect(tester.widget<TextField>(find.byKey(const ValueKey('composer'))).controller!.text, '批量图片说明');
    await tester.runAsync(() async {
      await tester.tap(find.byTooltip('添加附件'));
      for (var i = 0; i < 100; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        if (((vault.snapshot['drafts'] as Map<String, dynamic>)['personal']['attachments'] as List<dynamic>).length == 3) break;
      }
    });
    await tester.pumpAndSettle();
    expect((vault.snapshot['drafts'] as Map<String, dynamic>)['personal']['attachments'], hasLength(3));
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, '发送')).onPressed, isNotNull);
    await tester.runAsync(() async {
      await tester.tap(find.text('发送'));
      for (var i = 0; i < 100; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        if (((((vault.snapshot['rooms'] as List<dynamic>).first as Map<String, dynamic>)['messages']) as List<dynamic>).length > before) break;
      }
    });
    await tester.pumpAndSettle();
    final records = ((vault.snapshot['rooms'] as List<dynamic>).first as Map<String, dynamic>)['messages'] as List<dynamic>;
    expect(
      records,
      hasLength(before + 1),
      reason:
          'sequence=${vault.snapshot['nextSequence']}; composer=${tester.widget<TextField>(find.byKey(const ValueKey('composer'))).controller!.text.isEmpty ? 'empty' : 'not-empty'}; notices=${find.byType(SnackBar).evaluate().length}',
    );
    final album = records.last as Map<String, dynamic>;
    expect(album['kind'], 'bundle');
    expect(album['items'], hasLength(3));
    expect(album['text'], '批量图片说明');
    expect(find.byKey(const ValueKey('pending-attachments')), findsNothing);
    expect((vault.snapshot['drafts'] as Map<String, dynamic>).containsKey('personal'), isFalse);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final firstThumbnail = find.descendant(of: find.byKey(ValueKey('album-image-${album['id']}-0')), matching: find.byType(Image));
    final provider = tester.widget<Image>(firstThumbnail).image;
    tester.view.physicalSize = const Size(391, 844);
    await tester.pumpAndSettle();
    expect(tester.widget<Image>(firstThumbnail).image, provider);
    tester.view.physicalSize = const Size(390, 844);
    await tester.pumpAndSettle();
    if (Platform.environment['LANCHAT_PREVIEWS'] == '1') {
      await expectLater(find.byType(Scaffold), matchesGoldenFile(Uri.file('${Directory.current.parent.parent.path}/docs/ui-v1-album-phone.png')));
    }
    await tester.tap(find.byKey(ValueKey('album-image-${album['id']}-0')));
    await tester.pumpAndSettle();
    expect(find.text('1 / 2'), findsOneWidget);
    await tester.tap(find.byTooltip('下一张'));
    await tester.pumpAndSettle();
    expect(find.text('2 / 2'), findsOneWidget);
    await tester.drag(find.byKey(const ValueKey('gallery-pages')), const Offset(500, 0));
    await tester.pumpAndSettle();
    expect(find.text('1 / 2'), findsOneWidget);
    final target = find.descendant(of: find.byKey(const ValueKey('gallery-image-0')), matching: find.byType(Image));
    await tester.runAsync(() => precacheImage(tester.widget<Image>(target).image, tester.element(target)));
    await tester.pumpAndSettle();
    expect(tester.getSize(target).width, greaterThan(0));
    await tester.tap(target);
    await tester.pump(const Duration(milliseconds: 70));
    await tester.tap(target);
    await tester.pumpAndSettle();
    expect(
      find
          .byType(InteractiveViewer)
          .evaluate()
          .any((element) => (element.widget as InteractiveViewer).transformationController!.value.getMaxScaleOnAxis() > 1),
      isTrue,
    );
    final pages = find.byKey(const ValueKey('gallery-pages'));
    await tester.tapAt(tester.getTopLeft(pages) + const Offset(24, 24));
    await tester.pumpAndSettle();
    expect(pages, findsNothing);
    tester.view.physicalSize = const Size(1200, 850);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('album-image-${album['id']}-0')));
    await tester.pumpAndSettle();
    expect(pages, findsOneWidget);
    await tester.tapAt(tester.getTopLeft(pages) + const Offset(30, 30), kind: ui.PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(pages, findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('the photo entry accepts videos and does not mark them as images', (tester) async {
    final original = FilePickerPlatform.instance;
    final picker = _BatchPicker(Uint8List.fromList([1, 2, 3]), video: true);
    FilePickerPlatform.instance = picker;
    addTearDown(() => FilePickerPlatform.instance = original);
    await tester.pumpWidget(
      MaterialApp(
        theme: chatTheme(),
        home: ChatWorkspace(vault: vault, onLock: () async {}),
      ),
    );
    await tester.runAsync(() async {
      await tester.tap(find.byTooltip('添加图片'));
      for (var i = 0; i < 100; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        final drafts = vault.snapshot['drafts'] as Map?;
        if ((drafts?['personal']?['attachments'] as List?)?.any((item) => item['name'] == 'movie.mov') == true) break;
      }
    });
    await tester.pumpAndSettle();
    expect(picker.type, FileType.media);
    final files = ((vault.snapshot['drafts'] as Map)['personal']['attachments'] as List).cast<Map<String, dynamic>>();
    final movie = files.singleWhere((item) => item['name'] == 'movie.mov');
    expect(movie['isImage'], isFalse);
    expect(find.byIcon(Icons.play_circle_outline_rounded), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('existing room hides unrelated and removed offline devices on desktop and phone', (tester) async {
    late LocalVault local;
    late DeviceSession session;
    late String offlineId;
    await tester.runAsync(() async {
      final replica = await SecureReplica.initialize({'rooms': []}, '本机');
      final offline = await DeviceIdentity.create('移除前的 iPhone');
      offlineId = offline.id;
      for (final device in [offline, await DeviceIdentity.create('无关的旧 iPhone')]) {
        await replica.trustPeer(await device.profile(), List.filled(32, 1), ['127.0.0.1'], 53318);
      }
      local = await LocalVault.create(File('${directory.path}/device-lists.vault'), 'short', replica.snapshot);
      session = await DeviceSession.open(local, '本机', bindAddress: InternetAddress.loopbackIPv4, port: 0, allowLoopback: true, autoSync: false);
    });
    addTearDown(() async {
      await session.close();
      await local.close();
    });
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    Future<void> open(Size screen, List<String> members) async {
      tester.view.physicalSize = screen;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: NewConversationDialog(
              key: ValueKey(members.join()),
              currentDevice: session.deviceId,
              devices: const [],
              session: session,
              initialName: '当前会话',
              initialMembers: members,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await open(const Size(1200, 850), [offlineId]);
    await tester.tap(find.text('隐藏 1'));
    await tester.pumpAndSettle();
    expect(find.text('移除前的 iPhone'), findsOneWidget);
    expect(find.text('无关的旧 iPhone'), findsNothing);
    await open(const Size(390, 844), []);
    await tester.tap(find.text('隐藏 0'));
    await tester.pumpAndSettle();
    expect(find.text('移除前的 iPhone'), findsNothing);
    expect(find.text('无关的旧 iPhone'), findsNothing);
    await tester.tap(find.text('添加设备'));
    await tester.pumpAndSettle();
    expect(find.text('无关的旧 iPhone'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('conversation creation chooses real paired devices and right click deletes the conversation', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: chatTheme(),
        home: ChatWorkspace(vault: vault, onLock: () async {}),
      ),
    );
    await tester.runAsync(() async {
      await tester.tap(find.byTooltip('新建会话'));
    });
    await tester.pumpAndSettle();
    expect(find.text('同步设备'), findsOneWidget);
    expect(find.text('办公室电脑'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, '临时资料');
    await tester.tap(find.text('办公室电脑'));
    await tester.pump();
    await tester.runAsync(() async {
      await tester.tap(find.text('创建'));
      for (var i = 0; i < 100; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        if ((vault.snapshot['rooms'] as List<dynamic>).length == 3) break;
      }
    });
    await tester.pumpAndSettle();
    final room = (vault.snapshot['rooms'] as List<dynamic>).last as Map<String, dynamic>;
    expect(room['memberIds'], contains('office'));
    await tester.runAsync(() async {
      await tester.tapAt(tester.getCenter(find.byKey(ValueKey('room-${room['id']}'))), buttons: kSecondaryMouseButton);
    });
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.text('删除会话'));
    });
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(FilledButton, '删除会话'));
      for (var i = 0; i < 100; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        if ((vault.snapshot['deletedRooms'] as List<dynamic>).isNotEmpty) break;
      }
    });
    await tester.pumpAndSettle();
    expect(find.text('临时资料'), findsNothing);
    expect(vault.snapshot['deletedRooms'], hasLength(1));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('locking flushes an unsent draft and reopening restores it without sending', (tester) async {
    var locked = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: chatTheme(),
        home: ChatWorkspace(
          vault: vault,
          onLock: () async {
            locked = true;
          },
        ),
      ),
    );
    await tester.runAsync(() async {
      await tester.enterText(find.byKey(const ValueKey('composer')), '这段文字还没有发送');
      await tester.tap(find.byTooltip('锁定'));
      for (var i = 0; i < 100 && !locked; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await tester.pumpAndSettle();
    expect(locked, isTrue);
    expect((vault.snapshot['drafts'] as Map<String, dynamic>)['personal']['text'], '这段文字还没有发送');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      MaterialApp(
        theme: chatTheme(),
        home: ChatWorkspace(vault: vault, onLock: () async {}),
      ),
    );
    expect(tester.widget<TextField>(find.byKey(const ValueKey('composer'))).controller!.text, '这段文字还没有发送');
    expect(messageText('这段文字还没有发送'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('returning to the window within the grace period cancels automatic lock', (tester) async {
    final settings = LocalSettings(Directory('${directory.path}/grace'), windowsFiles: false);
    await tester.runAsync(() => settings.setUnlockDelay(1));
    final shell = DesktopShell();
    var locked = false;
    await tester.pumpWidget(
      MaterialApp(
        home: ChatWorkspace(
          vault: vault,
          shell: shell,
          settings: settings,
          onLock: () async {
            locked = true;
          },
        ),
      ),
    );
    shell.onVisibilityChanged!(false);
    await tester.pump(const Duration(seconds: 30));
    shell.onVisibilityChanged!(true);
    await tester.pump(const Duration(seconds: 40));
    expect(locked, isFalse);
    expect(find.byKey(const ValueKey('composer')), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    shell.dispose();
  });

  testWidgets('settings expose startup, tray behavior and minimize controls', (tester) async {
    final shell = DesktopShell()..trayReady = true;
    await tester.pumpWidget(
      MaterialApp(
        theme: chatTheme(),
        home: ChatWorkspace(vault: vault, shell: shell, onLock: () async {}),
      ),
    );
    await tester.tap(find.byTooltip('设置'));
    await tester.pumpAndSettle();
    expect(find.text('开机启动'), findsOneWidget);
    expect(find.text('启动时最小化'), findsOneWidget);
    expect(find.text('最小化到系统托盘'), findsOneWidget);
    expect(find.text('隐藏窗口时自动锁定'), findsOneWidget);
    if (Platform.environment['LANCHAT_PREVIEWS'] == '1') {
      await expectLater(find.byType(AlertDialog), matchesGoldenFile(Uri.file('${Directory.current.parent.parent.path}/docs/ui-v1-settings.png')));
    }
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    shell.dispose();
  });

  if (Platform.environment['LANCHAT_PREVIEWS'] == '1') {
    testWidgets('render V1 previews with synthetic content', (tester) async {
      final preview = await tester.runAsync(
        () => LocalVault.create(File('${directory.path}/preview.vault'), 'preview-only-password', {
          'rooms': [
            {
              'id': 'common',
              'name': '文件传输助手',
              'messages': [
                {'id': 1, 'kind': 'text', 'text': '把重要的想法，留在触手可及的地方。', 'time': '2026-11-07T02:42:00Z'},
                {'id': 2, 'kind': 'text', 'text': '整理好的资料放在这里，下次打开就能找到。', 'time': '2026-11-07T02:43:00Z'},
                {'id': 3, 'kind': 'file', 'name': '周末旅行计划.pdf', 'bytes': 'AQID', 'size': 284600, 'time': '2026-11-07T02:44:00Z'},
              ],
            },
            {'id': 'personal', 'name': '私人空间', 'messages': <Object?>[]},
            {'id': 'work', 'name': '工作资料', 'messages': <Object?>[]},
          ],
          'nextSequence': 4,
        }),
      );
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 800);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          theme: chatTheme(),
          home: ChatWorkspace(vault: preview!, onLock: () async {}),
        ),
      );
      await tester.pumpAndSettle();
      await expectLater(find.byType(Scaffold), matchesGoldenFile(Uri.file('${Directory.current.parent.parent.path}/docs/ui-v1-desktop.png')));
      tester.view.physicalSize = const Size(390, 844);
      tester.view.padding = const FakeViewPadding(top: 59, bottom: 34);
      tester.view.viewPadding = const FakeViewPadding(top: 59, bottom: 34);
      addTearDown(tester.view.resetPadding);
      addTearDown(tester.view.resetViewPadding);
      await tester.pumpAndSettle();
      await expectLater(find.byType(Scaffold), matchesGoldenFile(Uri.file('${Directory.current.parent.parent.path}/docs/ui-v1-home-phone.png')));
      await tester.tap(find.text('文件传输助手'));
      await tester.pumpAndSettle();
      await expectLater(find.byType(Scaffold), matchesGoldenFile(Uri.file('${Directory.current.parent.parent.path}/docs/ui-v1-phone.png')));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(preview.close);
    });
  }
}

class _BatchPicker extends FilePickerPlatform {
  final Uint8List bytes;
  final bool video;
  bool multiple = false;
  FileType? type;
  int calls = 0;
  _BatchPicker(this.bytes, {this.video = false});
  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
    bool cancelUploadOnWindowBlur = true,
  }) async {
    multiple = allowMultiple;
    this.type = type;
    if (video) return FilePickerResult([PlatformFile(name: 'movie.mov', size: bytes.length, bytes: bytes)]);
    return calls++ == 0
        ? FilePickerResult([
            PlatformFile(name: 'first.png', size: bytes.length, bytes: bytes),
            PlatformFile(name: 'second.png', size: bytes.length, bytes: bytes),
          ])
        : FilePickerResult([
            PlatformFile(name: 'notes.pdf', size: 3, bytes: Uint8List.fromList([1, 2, 3])),
          ]);
  }
}
