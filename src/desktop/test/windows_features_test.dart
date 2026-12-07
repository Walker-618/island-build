import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lanchat/app_theme.dart';
import 'package:lanchat/chat_workspace.dart';
import 'package:lanchat/message_content.dart';
import 'package:lanchat/image_clipboard.dart';
import 'package:lanchat_sync_core/lanchat_sync_core.dart';

void main() {
  testWidgets('Windows can open links and select a portion of message text', (tester) async {
    String? launched;
    const channel = MethodChannel('plugins.flutter.io/url_launcher');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'launch') launched = (call.arguments as Map)['url'] as String;
      return true;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 600,
            child: MessageContent(message: const {'id': 'link', 'kind': 'text', 'text': 'https://example.com'}, onExport: (_) async {}),
          ),
        ),
      ),
    );
    await tester.tap(find.byType(SelectableText));
    await tester.pumpAndSettle();
    expect(launched, 'https://example.com');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 600,
            child: MessageContent(
              message: const {'id': 'text', 'kind': 'text', 'text': 'Select only part of this longer message'},
              onExport: (_) async {},
            ),
          ),
        ),
      ),
    );
    final rect = tester.getRect(find.byType(SelectableText));
    await tester.dragFrom(Offset(rect.left + 3, rect.top + 12), const Offset(70, 0), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    final editable = tester.widget<EditableText>(find.byType(EditableText));
    expect(editable.controller.selection.isCollapsed, isFalse);
    final selected = editable.controller.selection.textInside(editable.controller.text);
    expect(selected, isNotEmpty);
    expect(selected.length, lessThan(editable.controller.text.length));
  }, skip: !Platform.isWindows);

  testWidgets('Windows pastes an image draft and can pin, rename and favorite its message', (tester) async {
    tester.view.physicalSize = const Size(1200, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    late Directory root;
    late LocalVault vault;
    late Uint8List png;
    await tester.runAsync(() async {
      root = await Directory.systemTemp.createTemp('island-windows-features-');
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawRect(const Rect.fromLTWH(0, 0, 20, 20), Paint()..color = Colors.green);
      final picture = recorder.endRecording();
      final image = await picture.toImage(20, 20);
      png = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
      image.dispose();
      picture.dispose();
      vault = await LocalVault.create(File('${root.path}/history.vault'), 'test-password', {
        'rooms': [
          {'id': 'a', 'name': 'A', 'messages': []},
          {'id': 'b', 'name': 'B', 'messages': []},
        ],
      });
    });
    addTearDown(
      () => tester.runAsync(() async {
        await vault.close();
        await root.delete(recursive: true);
      }),
    );
    const channel = MethodChannel('pasteboard');
    var copied = false;
    final clipboardCalls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      clipboardCalls.add(call.method);
      if (call.method == 'image') {
        final file = File('${root.path}/clipboard.png')..writeAsBytesSync(png);
        return file.path;
      }
      if (call.method == 'writeImage') {
        final file = File((call.arguments as Map)['fileName'] as String);
        expect(file.readAsBytesSync().take(8), png.take(8));
        copied = true;
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      MaterialApp(
        theme: chatTheme(),
        home: ChatWorkspace(vault: vault, onLock: () async {}),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('composer')));
    await tester.runAsync(() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      for (var i = 0; i < 100 && (vault.snapshot['drafts'] as Map?)?['a'] == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('pending-attachments')), findsOneWidget);
    expect((vault.snapshot['rooms'] as List).first['messages'], isEmpty);
    await tester.runAsync(() async {
      await tester.tap(find.text('发送'));
      for (var i = 0; i < 100 && ((vault.snapshot['rooms'] as List).first['messages'] as List).isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await tester.pumpAndSettle();
    final message = ((vault.snapshot['rooms'] as List).first['messages'] as List).single as Map;
    final thumb = find.byKey(ValueKey('album-image-${message['id']}-0'));
    await tester.tap(thumb, buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(find.text('复制图片'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    // Codec work uses the real engine clock. Verify the action in runAsync.
    await tester.runAsync(() async {
      await copyAttachmentImage(tester.element(thumb), (message['items'] as List).single as Map<String, dynamic>, null);
    });
    await tester.pumpAndSettle();
    expect(
      copied,
      isTrue,
      reason: '${clipboardCalls.join(',')} ${find.byType(SnackBar).evaluate().map((e) => ((e.widget as SnackBar).content as Text).data).join(', ')}',
    );
    await tester.tap(thumb, buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(find.text('收藏').last, findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      final document = ChatDocument.fromSnapshot(vault.snapshot);
      await vault.save(
        document.favoriteMessage('a', 'A', (document.messages('a')).single).setRoomPreference('b', pinned: true, title: '重新命名').snapshot,
      );
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: chatTheme(),
        home: ChatWorkspace(vault: vault, onLock: () async {}),
      ),
    );
    expect(find.text('重新命名'), findsOneWidget);
    expect(tester.getTopLeft(find.byKey(const ValueKey('room-b'))).dy, lessThan(tester.getTopLeft(find.byKey(const ValueKey('room-a'))).dy));
    await tester.tap(find.byTooltip('收藏'));
    await tester.pumpAndSettle();
    expect(find.textContaining('A · 消息'), findsOneWidget);
    expect(find.textContaining('收藏于'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('room-b')), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(find.text('取消置顶'), findsOneWidget);
    expect(find.text('修改标题'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !Platform.isWindows);
}
