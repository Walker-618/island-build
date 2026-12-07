import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:lanchat_sync_core/lanchat_sync_core.dart';
import 'package:test/test.dart';

void main() {
  test('streams a large file and 120 photos, with a verified receipt for each attachment', () async {
    final root = await Directory.systemTemp.createTemp('lanchat-stream-');
    final vaults = <LocalVault>[];
    final sessions = <DeviceSession>[];
    Future<DeviceSession> start(String name) async {
      final vault = await LocalVault.create(File('${root.path}/$name.vault'), 'a local test password', {'rooms': []});
      vaults.add(vault);
      final session = await DeviceSession.open(vault, name, bindAddress: InternetAddress.loopbackIPv4, port: 0, allowLoopback: true, autoSync: false);
      sessions.add(session);
      session.approvePair = (_) async => true;
      return session;
    }

    try {
      final sender = await start('sender');
      final receiver = await start('receiver');
      await receiver.pairNearby(NearbyEndpoint(['127.0.0.1'], sender.port));
      await sender.mutate((d) => d.addRoom('Files', memberIds: [receiver.deviceId]));
      final room = sender.document.rooms.single['id'] as String;
      final size = (int.tryParse(Platform.environment['LANCHAT_TRANSFER_TEST_MIB'] ?? '') ?? 20) * 1024 * 1024;
      final source = File('${root.path}/video.bin');
      final handle = await source.open(mode: FileMode.write);
      await handle.truncate(size);
      await handle.setPosition(size - 1);
      await handle.writeByte(42);
      await handle.close();
      final stageWatch = Stopwatch()..start();
      final video = await sender.attachments.stageFile(source);
      stageWatch.stop();
      final photos = [
        for (var i = 0; i < 120; i++) await sender.attachments.stageBytes(Uint8List.fromList([i])),
      ];
      final refs = [video, ...photos];
      final received = Completer<void>();
      final confirmed = Completer<void>();
      var observedPartial = false;
      final receiverUpdates = receiver.attachmentChanges.listen((_) {
        if (receiver.transfersFor(video.id).any((t) => t.bytes > 0 && t.bytes < size)) observedPartial = true;
        if (!received.isCompleted && refs.every(receiver.attachments.has)) received.complete();
      });
      final senderUpdates = sender.attachmentChanges.listen((_) {
        final complete = refs.every((ref) => sender.transfersFor(ref.id).any((t) => t.state == AttachmentTransferState.complete));
        if (!confirmed.isCompleted && complete) confirmed.complete();
      });
      try {
        final transferWatch = Stopwatch()..start();
        await sender.mutate(
          (d) => d.send(room, {
            'kind': 'bundle',
            'items': [
              {'name': 'video.bin', 'size': video.size, 'blob': video.toJson()},
              for (final (index, photo) in photos.indexed) {'name': 'photo-$index.jpg', 'size': photo.size, 'blob': photo.toJson(), 'isImage': true},
            ],
          }),
        );
        await sender.syncPeer(receiver.deviceId);
        await received.future.timeout(const Duration(minutes: 4));
        await confirmed.future.timeout(const Duration(seconds: 15));
        transferWatch.stop();
        final items = receiver.document.messages(room).single['items'] as List<dynamic>;
        expect(items, hasLength(121));
        expect(receiver.transfersFor(video.id).single.bytes, size);
        expect(sender.transfersFor(video.id).single.bytes, size);
        if (size >= 256 * 1024 * 1024) expect(observedPartial, isTrue);
        var savedBytes = 0;
        var lastByte = 0;
        await for (final chunk in receiver.attachments.open(video)) {
          savedBytes += chunk.length;
          if (chunk.isNotEmpty) lastByte = chunk.last;
        }
        expect(savedBytes, size);
        expect(lastByte, 42);
        expect(await receiver.attachments.preview(photos.last), [119]);
        final original = receiver.document.messages(room).single;
        await receiver.mutate((doc) => doc.favoriteMessage(room, 'Files', original));
        await receiver.mutate((doc) => doc.deleteForEveryone(room, original['id'] as String));
        expect(receiver.attachments.has(video), isTrue);
        expect(await receiver.attachments.preview(photos.last), [119]);
        await receiver.mutate((doc) => doc.removeFavorite(doc.favorites.single['id'] as String));
        for (var i = 0; i < 100 && receiver.attachments.has(video); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(receiver.attachments.has(video), isFalse);
        if (Platform.environment.containsKey('LANCHAT_TRANSFER_TEST_MIB')) {
          print(
            'Staged ${size ~/ (1024 * 1024)} MiB in ${stageWatch.elapsedMilliseconds} ms. '
            'Transferred file plus 120 photos with receipts in ${transferWatch.elapsedMilliseconds} ms.',
          );
        }
      } finally {
        await receiverUpdates.cancel();
        await senderUpdates.cancel();
      }
    } finally {
      for (final session in sessions.reversed) {
        await session.close();
      }
      for (final vault in vaults.reversed) {
        await vault.close();
      }
      await root.delete(recursive: true);
    }
  }, timeout: Timeout(Duration(minutes: 5)));

  test('a truncated encrypted attachment never becomes available', () async {
    final root = await Directory.systemTemp.createTemp('lanchat-incomplete-');
    try {
      final sender = AttachmentStore(Directory('${root.path}/sender'));
      final receiver = AttachmentStore(Directory('${root.path}/receiver'));
      final ref = await sender.stageBytes(Uint8List(AttachmentStore.chunkBytes * 2));
      final file = sender.ciphertext(ref);
      final size = await file.length();
      await expectLater(receiver.receive(ref, file.openRead(0, size - 1), onBytes: (_) {}), throwsA(anything));
      expect(receiver.has(ref), isFalse);
      expect(await receiver.directory.list().isEmpty, isTrue);
    } finally {
      await root.delete(recursive: true);
    }
  });
}
