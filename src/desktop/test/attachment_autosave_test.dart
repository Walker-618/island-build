import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lanchat/attachment_autosave.dart';
import 'package:lanchat/local_settings.dart';
import 'package:lanchat_sync_core/lanchat_sync_core.dart';

class _LocalHttp extends HttpOverrides {}

void main() {
  test(
    'a received file auto-saves after actual HTTP transfer and stays deduplicated after restart',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final root = await Directory.systemTemp.createTemp('island-auto-receive-');
      final sessions = <DeviceSession>[];
      final vaults = <LocalVault>[];
      AttachmentAutoSave? autoSave;
      Future<DeviceSession> start(String name) async {
        final vault = await LocalVault.create(File('${root.path}/$name.vault'), 'test-password', {'rooms': []});
        vaults.add(vault);
        final session = await DeviceSession.open(
          vault,
          name,
          bindAddress: InternetAddress.loopbackIPv4,
          port: 0,
          allowLoopback: true,
          autoSync: false,
        );
        sessions.add(session);
        session.approvePair = (_) async => true;
        return session;
      }

      try {
        final sender = await start('sender');
        final receiver = await start('receiver');
        await receiver.pairNearby(NearbyEndpoint(['127.0.0.1'], sender.port));
        final settings = LocalSettings(Directory('${root.path}/export'), windowsFiles: true);
        var failed = false;
        autoSave = AttachmentAutoSave(receiver, settings, onError: () => failed = true);
        await sender.mutate((doc) => doc.addRoom('received', memberIds: [receiver.deviceId]));
        final room = sender.document.rooms.single['id'] as String;
        final file = await File('${root.path}/video.mp4').writeAsBytes([1, 2, 3, 4]);
        final ref = await sender.attachments.stageFile(file);
        final done = receiver.attachmentChanges.firstWhere((_) => receiver.attachments.has(ref));
        await sender.mutate((doc) => doc.send(room, {'kind': 'file', 'name': 'video.mp4', 'size': ref.size, 'blob': ref.toJson()}));
        await sender.syncPeer(receiver.deviceId);
        await done.timeout(const Duration(seconds: 10));
        await autoSave.flush();
        expect(failed, isFalse);
        final saved = await settings.filesDirectory
            .list(recursive: true)
            .where((entry) => entry is File && entry.path.endsWith('video.mp4'))
            .cast<File>()
            .single;
        expect(await saved.readAsBytes(), [1, 2, 3, 4]);
        await autoSave.close();
        autoSave = AttachmentAutoSave(receiver, settings, onError: () => failed = true);
        await autoSave.flush();
        expect(await settings.filesDirectory.list(recursive: true).where((entry) => entry is File).length, 1);
        expect(failed, isFalse);
      } finally {
        await autoSave?.close();
        for (final session in sessions.reversed) {
          await session.close();
        }
        for (final vault in vaults.reversed) {
          await vault.close();
        }
        await root.delete(recursive: true);
      }
    }, _LocalHttp()),
  );
}
