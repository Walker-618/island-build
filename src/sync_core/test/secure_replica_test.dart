import 'dart:convert';
import 'package:lanchat_sync_core/lanchat_sync_core.dart';
import 'package:test/test.dart';

Future<SecureReplica> device(String name) => SecureReplica.initialize({'rooms': <Object?>[]}, name);
Future<void> pair(SecureReplica a, SecureReplica b) async {
  final key = secureRandomBytes(32);
  await a.trustPeer(await b.identity.profile(), key, ['127.0.0.1'], 1);
  await b.trustPeer(await a.identity.profile(), key, ['127.0.0.1'], 1);
}

Future<void> copy(SecureReplica a, SecureReplica b) async => b.importFromPeer(a.identity.id, await a.exportForPeer(b.identity.id));
void main() {
  test('pairing binds ephemeral exchange to the two signing identities', () async {
    final a = await DeviceIdentity.create('a'), b = await DeviceIdentity.create('b');
    final ea = await WireCrypto.exchange.newKeyPair(), eb = await WireCrypto.exchange.newKeyPair();
    final pa = base64Encode((await ea.extractPublicKey()).bytes), pb = base64Encode((await eb.extractPublicKey()).bytes);
    final secret = secureRandomBytes(32);
    final ka = await WireCrypto.pairKey(secret, ea, pb, a.id, b.id, 'challenge');
    final kb = await WireCrypto.pairKey(secret, eb, pa, b.id, a.id, 'challenge');
    expect(ka, kb);
    expect(await WireCrypto.pairKey(secret, ea, pb, a.id, b.id, 'other challenge'), isNot(ka));
    final body = <String, dynamic>{'ephemeral': pa, 'hostId': b.id, 'requestId': 'challenge'};
    final signature = await a.sign('LanChat/pair-request/v1', body);
    expect(await WireCrypto.verify('LanChat/pair-request/v1', body, a.publicKey, signature), isTrue);
    expect(await WireCrypto.verify('LanChat/pair-request/v1', {...body, 'ephemeral': pb}, a.publicKey, signature), isFalse);
    expect(await WireCrypto.verify('LanChat/pair-request/v1', body, b.publicKey, signature), isFalse);
  });
  test('signed room follows phone between two LANs, private room never follows', () async {
    final home = await device('home'), phone = await device('phone'), office = await device('office');
    await pair(home, phone);
    await pair(phone, office);
    await copy(phone, home); // Signed directory introduces the office identity.
    await home.prepareLocal(home.document.addRoom('shared', memberIds: [phone.identity.id, office.identity.id]));
    final room = home.document.rooms.single['id'] as String;
    await home.prepareLocal(
      home.document.send(room, {
        'kind': 'bundle',
        'items': [
          {
            'name': 'photo.png',
            'bytes': base64Encode([1, 2, 3]),
            'size': 3,
          },
        ],
      }),
    );
    await home.prepareLocal(home.document.addRoom('private'));
    final packet = await home.exportForPeer(phone.identity.id);
    expect(jsonEncode(packet), isNot(contains('seed')));
    expect(jsonEncode(packet), isNot(contains('drafts')));
    await phone.importFromPeer(home.identity.id, packet);
    await copy(phone, office);
    expect(office.document.rooms.single['name'], 'shared');
    expect(office.document.messages(room).single['_proof'], home.document.messages(room).single['_proof']);
    await copy(phone, office);
    expect(office.document.messages(room), hasLength(1));
    await office.prepareLocal(office.document.deleteForEveryone(room, office.document.messages(room).single['id'] as String));
    await copy(office, phone);
    await copy(phone, home);
    expect(home.document.messages(room), isEmpty);
    await phone.importFromPeer(home.identity.id, packet);
    expect(phone.document.messages(room), isEmpty);
    await office.prepareLocal(office.document.deleteRoomForEveryone(room));
    await copy(office, phone);
    await copy(phone, home);
    expect(home.document.rooms, hasLength(1));
    final restarted = await SecureReplica.initialize(phone.snapshot, 'ignored');
    await restarted.importFromPeer(home.identity.id, packet);
    expect(restarted.document.rooms, isEmpty);
  });
  test('tampering and unauthorized room policies fail closed', () async {
    final a = await device('a'), b = await device('b');
    await pair(a, b);
    await a.prepareLocal(a.document.addRoom('room', memberIds: [b.identity.id]));
    final room = a.document.rooms.single['id'] as String;
    await a.prepareLocal(a.document.send(room, {'kind': 'text', 'text': 'secret'}));
    final packet = await a.exportForPeer(b.identity.id);
    ((packet['rooms'] as List).single as Map)['roomId'] = '${b.identity.id}-stolen';
    await expectLater(b.fork().importFromPeer(a.identity.id, packet), throwsFormatException);
    await copy(a, b);
    final raw = b.document.snapshot;
    (raw['rooms'] as List).cast<Map<String, dynamic>>().single['name'] = 'forged';
    await expectLater(b.prepareLocal(ChatDocument.fromSnapshot(raw)), throwsStateError);
  });
  test('removing a device rotates keys and sends no new data to it', () async {
    final a = await device('a'), b = await device('b');
    await pair(a, b);
    await a.prepareLocal(a.document.addRoom('shared', memberIds: [b.identity.id]));
    await copy(a, b);
    final room = a.document.rooms.single['id'] as String;
    final raw = a.document.snapshot;
    (raw['rooms'] as List).cast<Map<String, dynamic>>().single['memberIds'] = [a.identity.id];
    await a.prepareLocal(ChatDocument.fromSnapshot(raw));
    await a.prepareLocal(a.document.send(room, {'kind': 'text', 'text': 'after removal'}));
    final packet = await a.exportForPeer(b.identity.id);
    final bundle = (packet['rooms'] as List).single as Map;
    expect(bundle.containsKey('keys'), isFalse);
    expect(bundle.containsKey('records'), isFalse);
    await b.importFromPeer(a.identity.id, packet);
    expect(b.document.messages(room), isEmpty);
    await expectLater(b.prepareLocal(b.document.send(room, {'kind': 'text', 'text': 'denied'})), throwsStateError);
  });
  test('authenticated encryption rejects modified bytes and wrong context', () async {
    final key = secureRandomBytes(32);
    final box = await WireCrypto.seal({'text': 'private'}, key, 'a');
    expect(await WireCrypto.open(box, key, 'a'), {'text': 'private'});
    await expectLater(WireCrypto.open(box, key, 'b'), throwsA(anything));
    box['body'] = base64Encode([1, 2, 3]);
    await expectLater(WireCrypto.open(box, key, 'a'), throwsA(anything));
  });
}
