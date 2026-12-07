import 'dart:convert';
import 'package:cryptography/cryptography.dart';
import 'attachment_store.dart';
import 'chat_document.dart';
import 'json_values.dart';
import 'wire_crypto.dart';

Map<String, dynamic> _withoutSignature(Map<String, dynamic> value) => {...value}..remove('signature');
Map<String, dynamic> _withoutProof(Map<String, dynamic> value) => {...value}..remove('_proof');
Future<String> _digest(Object? value) async => base64Encode((await Sha256().hash(utf8.encode(canonicalJson(value)))).bytes);

/// A signed room projection. This class is used only inside a serialized vault
/// transaction. No private root snapshot is ever returned by exportForPeer.
class SecureReplica {
  final DeviceIdentity identity;
  ChatDocument document;
  final Map<String, dynamic> network;
  SecureReplica._(this.identity, this.document, this.network);

  static Future<SecureReplica> initialize(Map<String, Object?> snapshot, String name, {bool replaceName = false}) async {
    final net = copyJsonMap((snapshot['network'] as Map<String, dynamic>?) ?? {});
    final identity = net['identity'] == null
        ? await DeviceIdentity.create(name)
        : await DeviceIdentity.restore(net['identity'] as Map<String, dynamic>, name: replaceName ? name : null);
    net['identity'] = await identity.exportSecret();
    net['profiles'] ??= <String, dynamic>{};
    net['peers'] ??= <String, dynamic>{};
    net['grants'] ??= <String, dynamic>{};
    net['roomKeys'] ??= <String, dynamic>{};
    (net['profiles'] as Map<String, dynamic>)[identity.id] = await identity.profile();
    final old = ChatDocument.fromSnapshot(snapshot);
    final raw = old.snapshot..remove('network');
    if (snapshot['network'] == null) {
      final oldId = old.deviceId;
      final roomIds = <String, String>{};
      for (final room in (raw['rooms']! as List<dynamic>).cast<Map<String, dynamic>>()) {
        final id = room['id'] as String;
        final global = '${identity.id}_$id';
        roomIds[id] = global;
        room['id'] = global;
        room['ownerId'] = identity.id;
        room['memberIds'] = [identity.id];
      }
      for (final key in ['deletions', 'deletedRooms']) {
        for (final event in (raw[key]! as List<dynamic>).cast<Map<String, dynamic>>()) {
          event['roomId'] = roomIds[event['roomId']] ?? '${identity.id}_${event['roomId']}';
          if (event['by'] == oldId) event['by'] = identity.id;
        }
      }
      final drafts = raw['drafts'] as Map<String, dynamic>? ?? {};
      raw['drafts'] = {for (final entry in drafts.entries) (roomIds[entry.key] ?? entry.key): entry.value};
      raw['deviceId'] = identity.id;
    }
    final replica = SecureReplica._(identity, ChatDocument.fromSnapshot(raw), net);
    // An older client may have saved the signed removal while keeping the
    // former member's local archive. Apply it when that client upgrades.
    for (final room in replica.grants.keys) {
      for (final policy in replica._history(room).reversed) {
        if (replica._member(policy, identity.id)) break;
        if (replica._purgesCopy(policy)) {
          replica._removeLocalRoomCopy(room);
          break;
        }
      }
    }
    await replica.prepareLocal(replica.document);
    return replica;
  }

  SecureReplica fork() => SecureReplica._(identity, document.copy(), copyJsonMap(network));
  Map<String, Object?> get snapshot => {...document.snapshot, 'network': copyJsonMap(network)};
  bool sameContentAs(SecureReplica other) => document.sameContentAs(other.document) && sameJson(network, other.network);
  Map<String, dynamic> get profiles => network['profiles'] as Map<String, dynamic>;
  Map<String, dynamic> get peers => network['peers'] as Map<String, dynamic>;
  Map<String, dynamic> get grants => network['grants'] as Map<String, dynamic>;
  Map<String, dynamic> get roomKeys => network['roomKeys'] as Map<String, dynamic>;

  List<Map<String, dynamic>> _history(String room) => ((grants[room] as List<dynamic>?) ?? []).cast<Map<String, dynamic>>();
  Map<String, dynamic> _current(String room) => _history(room).last;
  bool _member(Map<String, dynamic> policy, String id) =>
      (policy['members'] as List<dynamic>).cast<Map<String, dynamic>>().any((member) => member['id'] == id);
  Map<String, dynamic> _profileIn(Map<String, dynamic> policy, String id) =>
      (policy['members'] as List<dynamic>).cast<Map<String, dynamic>>().singleWhere((member) => member['id'] == id);

  bool _purgesCopy(Map<String, dynamic> policy) => (policy['purgeCopies'] as List<dynamic>?)?.contains(identity.id) ?? false;

  void _removeLocalRoomCopy(String room) {
    document = document.removeRoomCopy(room);
    roomKeys.remove(room);
  }

  List<Map<String, dynamic>> get deviceList => profiles.entries
      .where((entry) => entry.key != identity.id)
      .map((entry) => {...entry.value as Map<String, dynamic>, 'paired': peers.containsKey(entry.key), 'trusted': true})
      .toList();

  Future<void> trustPeer(Map<String, dynamic> profile, List<int> key, List<String> addresses, int port) async {
    if (!await DeviceIdentity.verifyProfile(profile) || profile['id'] == identity.id || key.length != 32)
      throw const FormatException('Invalid device pairing');
    profiles[profile['id'] as String] = copyJsonMap(profile);
    peers[profile['id'] as String] = {'profile': copyJsonMap(profile), 'key': base64Encode(key), 'addresses': addresses, 'port': port};
    _refreshDevices();
  }

  void _refreshDevices() {
    document = document.withDevices(deviceList);
  }

  Future<void> prepareLocal(ChatDocument next, {bool purgeRemovedCopies = false}) async {
    final raw = next.snapshot;
    for (final room in (raw['rooms']! as List<dynamic>).cast<Map<String, dynamic>>()) {
      final roomId = room['id'] as String;
      final history = _history(roomId);
      final members = (room['memberIds'] as List<dynamic>).cast<String>().toSet().toList()..sort();
      if (history.isEmpty ||
          canonicalJson(members) !=
              canonicalJson((history.last['members'] as List<dynamic>).cast<Map<String, dynamic>>().map((m) => m['id'] as String).toList()..sort()) ||
          room['name'] != history.last['name']) {
        if (history.isNotEmpty && history.last['ownerId'] != identity.id) throw StateError('Only the managing device may change members');
        if (history.length >= 100) throw StateError('Room policy revision limit reached');
        if (!members.contains(identity.id)) throw StateError('The managing device must remain a member');
        final memberProfiles = <Map<String, dynamic>>[];
        for (final member in members) {
          final profile = profiles[member] as Map<String, dynamic>?;
          if (profile == null || !await DeviceIdentity.verifyProfile(profile)) throw StateError('Unknown device identity');
          memberProfiles.add(profile);
        }
        final revision = history.length + 1;
        final removed = purgeRemovedCopies && history.isNotEmpty
            ? (history.last['members'] as List<dynamic>)
                  .map((member) => (member as Map<String, dynamic>)['id'] as String)
                  .where((id) => !members.contains(id))
                  .toList()
            : <String>[];
        final policy = <String, dynamic>{
          'roomId': roomId,
          'ownerId': identity.id,
          'ownerPublicKey': identity.publicKey,
          'revision': revision,
          'epoch': revision,
          'name': room['name'],
          'members': memberProfiles,
          'history': 'all',
          if (removed.isNotEmpty) 'purgeCopies': removed,
          'previous': history.isEmpty ? '' : await _digest(history.last),
        };
        policy['signature'] = await identity.sign('LanChat/room-grant/v1', policy);
        grants[roomId] = [...history, policy];
        roomKeys.putIfAbsent(roomId, () => <String, dynamic>{});
        (roomKeys[roomId] as Map<String, dynamic>)[revision.toString()] = base64Encode(secureRandomBytes(32));
      }
      room['ownerId'] = _current(roomId)['ownerId'];
      for (final message in (room['messages'] as List<dynamic>).cast<Map<String, dynamic>>()) {
        if (message['_proof'] == null) await _signRecord(roomId, 'message', message);
      }
    }
    for (final kind in ['deletions', 'deletedRooms']) {
      for (final record in (raw[kind]! as List<dynamic>).cast<Map<String, dynamic>>()) {
        final room = record['roomId'] as String;
        if (record['_proof'] == null && _history(room).isNotEmpty) {
          record['by'] = identity.id;
          await _signRecord(room, kind, record);
        }
      }
    }
    document = ChatDocument.fromSnapshot(raw);
    _refreshDevices();
  }

  Future<void> _signRecord(String room, String kind, Map<String, dynamic> record) async {
    await _validateRecord(kind == 'message' ? 'messages' : kind, record);
    final policy = _current(room);
    if (!_member(policy, identity.id)) throw StateError('This device is no longer authorized');
    final body = {'roomId': room, 'kind': kind, 'revision': policy['revision'], 'record': _withoutProof(record)};
    record['_proof'] = {'author': identity.id, 'revision': policy['revision'], 'signature': await identity.sign('LanChat/room-event/v1', body)};
  }

  static Future<void> _validateRecord(String kind, Map<String, dynamic> record) => runForLargeJson(record, () => _validateRecordBody(kind, record));

  static void _validateRecordBody(String kind, Map<String, dynamic> record) {
    if (record['id'] is! String ||
        (record['id'] as String).isEmpty ||
        (record['id'] as String).length > 256 ||
        record['time'] is! String ||
        DateTime.tryParse(record['time'] as String) == null)
      throw const FormatException('Invalid event');
    if (kind != 'messages') {
      if (record['roomId'] is! String || record['by'] is! String || (kind == 'deletions' && record['messageId'] is! String))
        throw const FormatException('Invalid deletion');
      return;
    }
    if (!['text', 'file', 'bundle'].contains(record['kind']) ||
        (record['text'] != null && (record['text'] is! String || (record['text'] as String).length > 1024 * 1024)))
      throw const FormatException('Invalid message');
    if (record['kind'] == 'text' && record['text'] is! String) throw const FormatException('Missing text');
    final files = record['kind'] == 'bundle'
        ? (record['items'] as List<dynamic>).cast<Map<String, dynamic>>()
        : record['kind'] == 'file'
        ? [record]
        : <Map<String, dynamic>>[];
    var total = 0;
    for (final file in files) {
      final name = file['name'] as String;
      if (name.isEmpty || name.length > 255 || name.contains(RegExp(r'[/\\\x00]'))) throw const FormatException('Invalid filename');
      if (AttachmentRef.fromItem(file) != null) continue;
      final bytes = base64Decode(file['bytes'] as String);
      if (bytes.length > 8 * 1024 * 1024 || file['size'] != bytes.length) throw const FormatException('Invalid file size');
      total += bytes.length;
    }
    if (total > 16 * 1024 * 1024) throw const FormatException('Attachment batch too large');
  }

  Iterable<SharedAttachment> sharedAttachments(String peer) sync* {
    for (final room in document.rooms) {
      final id = room['id'] as String;
      final history = _history(id);
      if (history.isEmpty || !_member(history.last, identity.id) || !_member(history.last, peer)) continue;
      for (final message in document.messages(id)) {
        for (final item in attachmentItems(message)) {
          final ref = AttachmentRef.fromItem(item);
          if (ref != null) yield (roomId: id, messageId: message['id'] as String, ref: ref);
        }
      }
    }
  }

  static Iterable<Map<String, dynamic>> attachmentItems(Map<String, dynamic> message) {
    return switch (message['kind']) {
      'bundle' => (message['items'] as List<dynamic>).cast<Map<String, dynamic>>(),
      'file' => [message],
      _ => const <Map<String, dynamic>>[],
    };
  }

  Map<String, dynamic> _records(String room) => {
    'messages': document.rooms.any((value) => value['id'] == room) ? document.messages(room) : <Map<String, dynamic>>[],
    'deletions': document.deletions.where((event) => event['roomId'] == room).toList(),
    'deletedRooms': document.deletedRooms.where((event) => event['roomId'] == room).toList(),
  };
  String _eventId(String kind, Map<String, dynamic> record) => '$kind:${record['id']}';
  Map<String, dynamic> inventoryFor(String peer) {
    final inventory = <String, dynamic>{};
    for (final room in grants.keys) {
      final policy = _current(room);
      if (!_member(policy, identity.id) || !_member(policy, peer)) continue;
      final records = _records(room);
      inventory[room] = [
        for (final kind in records.keys)
          for (final record in (records[kind] as List<dynamic>).cast<Map<String, dynamic>>()) _eventId(kind, record),
      ];
    }
    return inventory;
  }

  Future<Map<String, dynamic>> exportForPeer(String peer, {Map<String, dynamic> remoteInventory = const {}, bool includeRecords = true}) async {
    if (!peers.containsKey(peer)) throw StateError('Unpaired peer');
    final bundles = <Map<String, dynamic>>[];
    for (final room in grants.keys) {
      final history = _history(room);
      final current = history.last;
      if (!_member(current, identity.id) || !history.any((policy) => _member(policy, peer))) continue;
      final active = _member(current, peer);
      final bundle = <String, dynamic>{'roomId': room, 'history': history};
      if (active) {
        bundle['keys'] = roomKeys[room];
        if (includeRecords) {
          final known = ((remoteInventory[room] as List<dynamic>?) ?? []).cast<String>().toSet();
          final records = _records(room);
          final missing = {
            for (final kind in records.keys)
              kind: (records[kind] as List<dynamic>).cast<Map<String, dynamic>>().where((record) => !known.contains(_eventId(kind, record))).toList(),
          };
          if (missing.values.any((events) => events.isNotEmpty)) {
            bundle['epoch'] = current['epoch'];
            bundle['records'] = await WireCrypto.seal(
              missing,
              base64Decode((roomKeys[room] as Map<String, dynamic>)[current['epoch'].toString()] as String),
              'LanChat/room/$room/${current['epoch']}',
            );
          }
        }
      }
      bundles.add(bundle);
    }
    return {'profiles': profiles.values.toList(), 'rooms': bundles, 'inventory': inventoryFor(peer)};
  }

  Future<void> importFromPeer(String peer, Map<String, dynamic> packet) async {
    if (!peers.containsKey(peer)) throw StateError('Unpaired peer');
    final contacts = (packet['profiles'] as List<dynamic>).cast<Map<String, dynamic>>();
    if (contacts.length > 64) throw const FormatException('Too many devices');
    for (final contact in contacts) {
      final id = contact['id'] as String;
      // A device may refresh its own name. A relay can introduce a device,
      // but may still carry its older profile after the device renames itself.
      if (id == identity.id || (id != peer && profiles.containsKey(id))) continue;
      if (sameJson(profiles[id], contact)) continue;
      if (!await DeviceIdentity.verifyProfile(contact)) throw const FormatException('Invalid device directory');
      profiles[id] = copyJsonMap(contact);
    }
    final bundles = (packet['rooms'] as List<dynamic>).cast<Map<String, dynamic>>();
    if (bundles.length > 100) throw const FormatException('Too many rooms');
    for (final bundle in bundles) {
      await _importRoom(peer, bundle);
    }
    _refreshDevices();
  }

  Future<void> _validateHistory(String room, List<Map<String, dynamic>> history, {required int verifiedPrefix}) async {
    if (history.isEmpty || history.length > 100) throw const FormatException('Invalid policy history');
    final owner = history.first['ownerId'];
    if (!room.startsWith('${owner}_') && !room.startsWith('${owner}-')) throw const FormatException('Room owner namespace mismatch');
    for (var i = verifiedPrefix; i < history.length; i++) {
      final policy = history[i];
      if (policy['name'] is! String || (policy['name'] as String).isEmpty || (policy['name'] as String).length > 80)
        throw const FormatException('Invalid room name');
      if (policy['roomId'] != room ||
          policy['ownerId'] != owner ||
          policy['ownerId'] != await WireCrypto.fingerprint(policy['ownerPublicKey'] as String) ||
          policy['revision'] != i + 1 ||
          policy['epoch'] != i + 1 ||
          policy['history'] != 'all' ||
          policy['previous'] != (i == 0 ? '' : await _digest(history[i - 1])) ||
          !await WireCrypto.verify(
            'LanChat/room-grant/v1',
            _withoutSignature(policy),
            policy['ownerPublicKey'] as String,
            policy['signature'] as String,
          )) {
        throw const FormatException('Invalid managing-device authorization');
      }
      final members = (policy['members'] as List<dynamic>).cast<Map<String, dynamic>>();
      if (members.map((m) => m['id']).toSet().length != members.length) throw const FormatException('Duplicate member');
      if (members.isEmpty || members.length > 32 || !_member(policy, owner as String)) throw const FormatException('Invalid members');
      for (final member in members) {
        if (!await DeviceIdentity.verifyProfile(member)) throw const FormatException('Invalid member key');
      }
      if (policy['purgeCopies'] case final List<dynamic> removed) {
        if (i == 0 ||
            removed.toSet().length != removed.length ||
            removed.any((id) => id is! String || !_member(history[i - 1], id) || _member(policy, id))) {
          throw const FormatException('Invalid room copy deletion');
        }
      } else if (policy.containsKey('purgeCopies')) {
        throw const FormatException('Invalid room copy deletion');
      }
    }
  }

  Future<void> _importRoom(String peer, Map<String, dynamic> bundle) async {
    final room = bundle['roomId'] as String;
    if (room.length > 256) throw const FormatException('Invalid room identifier');
    final incoming = (bundle['history'] as List<dynamic>).cast<Map<String, dynamic>>();
    final existing = _history(room);
    final sharedLength = existing.length < incoming.length ? existing.length : incoming.length;
    for (var i = 0; i < sharedLength; i++) {
      if (!sameJson(existing[i], incoming[i])) throw const FormatException('Conflicting room history');
    }
    await _validateHistory(room, incoming, verifiedPrefix: sharedLength);
    // An offline member can return with an older grant. Ignore that bundle so
    // the response can carry the newer, signed removal back to the member.
    if (incoming.length < existing.length) return;
    final history = incoming;
    final current = history.last;
    if (!_member(current, peer)) throw const FormatException('Peer cannot forward this room');
    final purged = history.skip(existing.length).any(_purgesCopy);
    if (existing.isEmpty && !purged && !_member(current, identity.id)) throw const FormatException('Room not authorized for this device');
    grants[room] = history;
    if (purged) _removeLocalRoomCopy(room);
    if (!_member(current, identity.id) && !document.rooms.any((value) => value['id'] == room)) return;
    final alreadyDeleted = document.deletedRooms.any((event) => event['roomId'] == room);
    if (!alreadyDeleted && (incoming.length > existing.length || !document.rooms.any((value) => value['id'] == room))) {
      final raw = document.snapshot;
      final rooms = (raw['rooms']! as List<dynamic>).cast<Map<String, dynamic>>();
      final target = rooms.where((value) => value['id'] == room).firstOrNull;
      final metadata = {
        'id': room,
        'name': current['name'],
        'ownerId': current['ownerId'],
        'memberIds': (current['members'] as List<dynamic>).map((value) => (value as Map<String, dynamic>)['id']).toList(),
      };
      if (target == null) {
        rooms.add({...metadata, 'messages': <Object?>[]});
      } else {
        target.addAll(metadata);
      }
      document = ChatDocument.fromSnapshot(raw);
    }
    if (!_member(current, identity.id)) return;
    final suppliedKeys = bundle['keys'] as Map<String, dynamic>? ?? {};
    roomKeys.putIfAbsent(room, () => <String, dynamic>{});
    final keys = roomKeys[room] as Map<String, dynamic>;
    for (final entry in suppliedKeys.entries) {
      final epoch = int.tryParse(entry.key);
      if (epoch == null || epoch < 1 || epoch > history.length || base64Decode(entry.value as String).length != 32)
        throw const FormatException('Invalid room key');
      if (keys.containsKey(entry.key) && keys[entry.key] != entry.value) throw const FormatException('Conflicting room key');
      keys[entry.key] = entry.value;
    }
    if (bundle['records'] == null) return;
    final epoch = bundle['epoch'] as int;
    if (epoch != current['epoch'] || !keys.containsKey(epoch.toString())) throw const FormatException('Invalid room epoch');
    final records = await WireCrypto.open(
      bundle['records'] as Map<String, dynamic>,
      base64Decode(keys[epoch.toString()] as String),
      'LanChat/room/$room/$epoch',
    );
    for (final kind in ['messages', 'deletions', 'deletedRooms']) {
      final list = (records[kind] as List<dynamic>).cast<Map<String, dynamic>>();
      if (list.length > 10000) throw const FormatException('Too many records');
      for (final record in list) {
        await _validateRecord(kind, record);
        final proof = record['_proof'] as Map<String, dynamic>;
        final revision = proof['revision'] as int;
        if (revision < 1 || revision > history.length || (record['id'] as String).length > 256)
          throw const FormatException('Invalid message identity');
        final policy = history[revision - 1];
        final author = proof['author'] as String;
        if (!_member(policy, author) || (kind != 'messages' && (record['roomId'] != room || record['by'] != author)))
          throw const FormatException('Event is not authorized');
        final body = {'roomId': room, 'kind': kind == 'messages' ? 'message' : kind, 'revision': revision, 'record': _withoutProof(record)};
        if (!await WireCrypto.verify('LanChat/room-event/v1', body, _profileIn(policy, author)['publicKey'] as String, proof['signature'] as String))
          throw const FormatException('Invalid original event signature');
        final local = (_records(room)[kind] as List<dynamic>).cast<Map<String, dynamic>>().where((value) => value['id'] == record['id']);
        if (local.isNotEmpty && !sameJson(local.single, record)) throw const FormatException('Conflicting event');
      }
    }
    final remote = ChatDocument.fromSnapshot({
      'deviceId': peer,
      'rooms': [
        {'id': room, 'name': current['name'], 'messages': records['messages']},
      ],
      'deletions': records['deletions'],
      'deletedRooms': records['deletedRooms'],
    });
    if (!document.rooms.any((value) => value['id'] == room) && !alreadyDeleted) throw StateError('Missing authorized room');
    document = document.mergeVerifiedRoom(remote, room);
  }
}
