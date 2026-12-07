import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lanchat/message_content.dart';
import 'package:lanchat_sync_core/lanchat_sync_core.dart';

// Restore real HTTP only for the local sessions in this test.
class _LoopbackHttp extends HttpOverrides {}

void main() {
  testWidgets('desktop and phone bubbles report 100% only after a confirmed transfer', (tester) async {
    late DeviceSession sender;
    late DeviceSession receiver;
    late String room;
    late AttachmentRef ref;
    final vaults = <LocalVault>[];
    final sessions = <DeviceSession>[];
    late Directory directory;
    Future<T?> withNetwork<T>(Future<T> Function() run) => tester.runAsync(() => HttpOverrides.runWithHttpOverrides(run, _LoopbackHttp()));

    Future<DeviceSession> start(String name) async {
      final vault = await LocalVault.create(File('${directory.path}/$name.vault'), 'attachment test password', {'rooms': []});
      vaults.add(vault);
      final session = await DeviceSession.open(vault, name, bindAddress: InternetAddress.loopbackIPv4, port: 0, allowLoopback: true, autoSync: false);
      sessions.add(session);
      session.approvePair = (_) async => true;
      return session;
    }

    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(() async {
      for (final session in sessions.reversed) {
        await session.close();
      }
      for (final vault in vaults.reversed) {
        await vault.close();
      }
      await directory.delete(recursive: true);
    });

    await withNetwork(() async {
      directory = await Directory.systemTemp.createTemp('lanchat-progress-ui-');
      sender = await start('电脑');
      receiver = await start('iPhone');
      await receiver.pairNearby(NearbyEndpoint(['127.0.0.1'], sender.port));
      await sender.mutate((d) => d.addRoom('传输', memberIds: [receiver.deviceId]));
      room = sender.document.rooms.single['id'] as String;
      final file = await File('${directory.path}/movie.mp4').writeAsBytes([1, 2, 3]);
      ref = await sender.attachments.stageFile(file);
      await sender.mutate((d) => d.send(room, {'kind': 'file', 'name': 'movie.mp4', 'size': ref.size, 'blob': ref.toJson()}));
    });

    Future<void> show(DeviceSession session, Size screen, double bubbleWidth) async {
      tester.view.physicalSize = screen;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topCenter,
              child: SizedBox(
                width: bubbleWidth,
                child: MessageContent(message: session.document.messages(room).single, session: session, onExport: (_) async {}),
              ),
            ),
          ),
        ),
      );
    }

    await show(sender, const Size(1200, 850), 480);
    expect(find.textContaining('100%'), findsNothing);
    await withNetwork(() async {
      final receipt = sender.attachmentChanges.firstWhere(
        (_) => sender.transfersFor(ref.id).any((transfer) => transfer.state == AttachmentTransferState.complete),
      );
      await sender.syncPeer(receiver.deviceId);
      await receipt.timeout(const Duration(seconds: 10));
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('对方已接收 100%'), findsOneWidget);
    expect(tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator)).value, 1);

    await show(receiver, const Size(390, 844), 278);
    await tester.pumpAndSettle();
    expect(find.textContaining('接收完成 100%'), findsOneWidget);
    expect(tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator)).value, 1);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
