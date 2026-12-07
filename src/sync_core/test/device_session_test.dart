import 'dart:io';
import 'package:lanchat_sync_core/lanchat_sync_core.dart';
import 'package:test/test.dart';

void main() {
  test('an offline removal purges only the selected room on the returning device', () async {
    final root = await Directory.systemTemp.createTemp('island-remove-room-');
    final sessions = <DeviceSession>[];
    final vaults = <LocalVault>[];
    addTearDown(() async {
      for (final session in sessions.reversed) {
        await session.close();
      }
      for (final vault in vaults.reversed) {
        await vault.close();
      }
      await root.delete(recursive: true);
    });
    Future<DeviceSession> start(String name, {bool reopen = false, String? newName}) async {
      final file = File('${root.path}/$name.vault');
      final vault = reopen ? await LocalVault.open(file, '6') : await LocalVault.create(file, '6', {'rooms': []});
      vaults.add(vault);
      final session = await DeviceSession.open(
        vault,
        newName ?? name,
        bindAddress: InternetAddress.loopbackIPv4,
        port: 0,
        allowLoopback: true,
        autoSync: false,
        replaceName: newName != null,
      );
      sessions.add(session);
      session.approvePair = (_) async => true;
      return session;
    }

    final owner = await start('owner');
    final phone = await start('phone');
    final endpoint = NearbyEndpoint(['127.0.0.1'], owner.port);
    await phone.pairNearby(endpoint);
    expect(owner.isPeerOnline(phone.deviceId), isTrue);
    await owner.mutate((doc) => doc.addRoom('remove', memberIds: [phone.deviceId]).addRoom('keep', memberIds: [phone.deviceId]));
    final removedRoom = owner.document.rooms.first['id'] as String;
    final keptRoom = owner.document.rooms.last['id'] as String;
    final file = await File('${root.path}/test.bin').writeAsBytes([1, 2, 3]);
    final ref = await owner.attachments.stageFile(file);
    await owner.mutate(
      (doc) => doc.send(removedRoom, {'kind': 'file', 'name': 'test.bin', 'size': ref.size, 'blob': ref.toJson()}).send(keptRoom, {
        'kind': 'text',
        'text': 'retain this',
      }),
    );
    final downloaded = phone.attachmentChanges.firstWhere((_) => phone.attachments.has(ref));
    await phone.syncPeer(owner.deviceId);
    await downloaded.timeout(const Duration(seconds: 10));
    await phone.saveDrafts({
      removedRoom: {'text': 'local draft'},
    });
    await phone.close();
    await phone.vault.close();
    await owner.syncPeer(phone.deviceId);
    expect(owner.isPeerOnline(phone.deviceId), isFalse);
    await owner.mutate((doc) {
      final snapshot = doc.snapshot;
      (snapshot['rooms'] as List).cast<Map<String, dynamic>>().first['memberIds'] = [owner.deviceId];
      return ChatDocument.fromSnapshot(snapshot);
    }, purgeRemovedCopies: true);
    expect(owner.document.messages(removedRoom), hasLength(1));

    final returned = await start('phone', reopen: true, newName: '海风青柚 37');
    expect(returned.deviceId, phone.deviceId);
    expect(returned.deviceName, '海风青柚 37');
    expect(returned.document.messages(removedRoom), hasLength(1));
    await returned.syncPeer(owner.deviceId);
    expect(owner.devices.single['name'], '海风青柚 37');
    expect(returned.document.rooms.map((room) => room['id']), [keptRoom]);
    expect(returned.document.messages(keptRoom).single['text'], 'retain this');
    expect(returned.document.drafts, isEmpty);
    expect((returned.vault.snapshot['network'] as Map)['roomKeys'], isNot(contains(removedRoom)));
    for (var i = 0; i < 50 && returned.attachments.has(ref); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(await returned.attachments.ciphertext(ref).exists(), isFalse);
    await returned.syncPeer(owner.deviceId);
    expect(returned.document.rooms.map((room) => room['id']), [keptRoom]);
    expect(owner.document.messages(removedRoom), hasLength(1));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('private endpoints only; DNS and public addresses are excluded', () {
    for (final ip in ['10.1.2.3', '172.16.0.2', '192.168.1.2', '169.254.1.2']) {
      expect(isLanAddress(InternetAddress(ip)), isTrue);
    }
    for (final ip in ['8.8.8.8', '172.32.1.2', '127.0.0.1', '::1']) {
      expect(isLanAddress(InternetAddress(ip)), isFalse);
    }
  });
  test('nearby pairing, offline ferry, encrypted drafts, deletion and restart over real HTTP', () async {
    final root = await Directory.systemTemp.createTemp('lanchat-network-');
    final vaults = <LocalVault>[];
    final sessions = <DeviceSession>[];
    Future<DeviceSession> make(String name) async {
      final v = await LocalVault.create(File('${root.path}/$name.vault'), 'a test password long enough', {'rooms': <Object?>[]});
      vaults.add(v);
      final s = await DeviceSession.open(v, name, bindAddress: InternetAddress.loopbackIPv4, port: 0, allowLoopback: true, autoSync: false);
      sessions.add(s);
      s.approvePair = (_) async => true;
      return s;
    }

    try {
      final home = await make('home'), phone = await make('phone'), office = await make('office');
      final homeEndpoint = NearbyEndpoint(['127.0.0.1'], home.port);
      await expectLater(phone.pairNearby(homeEndpoint, expectedId: office.deviceId), throwsFormatException);
      expect(phone.devices, isEmpty);
      String? outboundCode;
      home.approvePair = (profile) async {
        expect(profile['id'], phone.deviceId);
        expect(profile['pairCode'], outboundCode);
        return true;
      };
      await phone.pairNearby(
        homeEndpoint,
        expectedId: home.deviceId,
        onConfirm: (name, code) {
          expect(name, 'home');
          expect(code, matches(r'^[A-F0-9]{4}( [A-F0-9]{4}){3}$'));
          outboundCode = code;
        },
      );
      await phone.pairNearby(NearbyEndpoint(['127.0.0.1'], office.port));
      await phone.syncPeer(home.deviceId);
      await home.mutate((d) => d.addRoom('shared', memberIds: [phone.deviceId, office.deviceId]));
      final room = home.document.rooms.single['id'] as String;
      await home.mutate(
        (d) => d.send(room, {
          'kind': 'bundle',
          'text': 'ferry',
          'items': [
            {'name': 'photo.png', 'isImage': true, 'size': 3, 'bytes': 'AQID'},
            {'name': 'notes.pdf', 'size': 3, 'bytes': 'BAUG'},
          ],
        }),
      );
      await home.saveDrafts({
        room: {'text': 'never send this draft'},
      });
      await phone.syncPeer(home.deviceId);
      await phone.syncPeer(office.deviceId);
      expect(office.document.messages(room).single['text'], 'ferry');
      expect((office.document.messages(room).single['items'] as List<dynamic>)[1]['bytes'], 'BAUG');
      expect(office.document.snapshot['drafts'] ?? {}, isEmpty);
      expect(office.peerStatus[phone.deviceId], '已连接');
      // Local draft and network arrival are serialized through the same vault.
      await Future.wait([
        phone.saveDrafts({
          room: {'text': 'local draft'},
        }),
        home.mutate((d) => d.send(room, {'kind': 'text', 'text': 'second'})),
      ]);
      await phone.syncPeer(home.deviceId);
      expect(phone.document.messages(room), hasLength(2));
      expect((phone.document.snapshot['drafts'] as Map)[room], {'text': 'local draft'});
      await office.mutate((d) => d.deleteForEveryone(room, d.messages(room).single['id'] as String));
      await phone.syncPeer(office.deviceId);
      await phone.syncPeer(home.deviceId);
      expect(home.document.messages(room).single['text'], 'second');
      await office.mutate((d) => d.deleteRoomForEveryone(room));
      await phone.syncPeer(office.deviceId);
      await phone.syncPeer(home.deviceId);
      expect(home.document.rooms, isEmpty);
      expect(phone.document.rooms, isEmpty);
      final snapshot = vaults[0].snapshot;
      expect((snapshot['network'] as Map)['identity'], isNotNull);
      expect(await File('${root.path}/home.vault').readAsString(), isNot(contains('ferry')));
      // A declined invitation does not establish trust and can still be used
      // once, after a later explicit approval.
      final invite = await home.createInvitation();
      home.approvePair = (_) async => false;
      await expectLater(office.pair(invite), throwsA(isA<HttpException>()));
      expect(office.devices.singleWhere((d) => d['id'] == home.deviceId)['paired'], isFalse);
      home.approvePair = (_) async => true;
      await office.pair(invite);
      await expectLater(office.pair(invite), throwsA(isA<HttpException>()));
      // Reopening the actual encrypted file retains identity, trust and tombstones.
      await home.close();
      await vaults[0].close();
      final reopened = await LocalVault.open(File('${root.path}/home.vault'), 'a test password long enough');
      vaults.add(reopened);
      final resumed = await DeviceSession.open(
        reopened,
        'ignored',
        bindAddress: InternetAddress.loopbackIPv4,
        port: 0,
        allowLoopback: true,
        autoSync: false,
      );
      sessions.add(resumed);
      expect(resumed.deviceId, home.deviceId);
      expect(resumed.document.rooms, isEmpty);
      expect(resumed.document.deletedRooms, isNotEmpty);
      // Failed persistence must not publish an incoming room or report success.
      await vaults[1].close();
      await resumed.mutate((d) => d.addRoom('cannot commit', memberIds: [phone.deviceId]));
      await resumed.syncPeer(phone.deviceId);
      expect(phone.document.rooms, isEmpty);
      expect(resumed.peerStatus[phone.deviceId], '等待连接');
    } finally {
      for (final s in sessions) {
        await s.close();
      }
      for (final v in vaults) {
        await v.close();
      }
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
