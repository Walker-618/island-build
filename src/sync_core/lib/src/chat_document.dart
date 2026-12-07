import 'dart:math';

import 'json_values.dart';

/// Immutable local projection. Network callers MUST authenticate the room and
/// every event before calling mergeVerifiedRoom. A tombstone always wins over
/// an old message snapshot; absence from a snapshot is never a deletion.
class ChatDocument {
  final Map<String, Object?> _data;
  ChatDocument._(this._data);

  factory ChatDocument.fromSnapshot(Map<String, Object?> snapshot) {
    final next = copyJsonMap(snapshot);
    next['deviceId'] ??= List.generate(16, (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    next['nextSequence'] ??= 1;
    next['deletions'] ??= <Object?>[];
    next['deletedRooms'] ??= <Object?>[];
    next['rooms'] ??= <Object?>[];
    for (final rawRoom in next['rooms']! as List<dynamic>) {
      final room = rawRoom as Map<String, dynamic>;
      room['messages'] ??= <Object?>[];
      room['memberIds'] ??= [next['deviceId']];
      for (final rawMessage in room['messages'] as List<dynamic>) {
        final message = rawMessage as Map<String, dynamic>;
        if (message['id'] is int) message['id'] = 'legacy-${next['deviceId']}-${message['id']}';
      }
    }
    next['schema'] = 2;
    return ChatDocument._(next);
  }

  Map<String, Object?> get snapshot => copyJsonMap(_data);
  Map<String, Object?> get drafts => copyJsonMap(_data['drafts'] as Map<String, Object?>? ?? const {});
  ChatDocument copy() => ChatDocument._(snapshot);
  bool sameContentAs(ChatDocument other) => sameJson(_data, other._data);

  ChatDocument withDrafts(Map<String, Object?> drafts) {
    if (sameJson(_data['drafts'], drafts)) return this;
    return ChatDocument._({..._data, 'drafts': copyJsonMap(drafts)});
  }

  ChatDocument withDevices(List<Map<String, dynamic>> devices) {
    if (sameJson(_data['devices'], devices)) return this;
    return ChatDocument._({..._data, 'devices': devices.map(copyJsonMap).toList()});
  }

  List<Map<String, dynamic>> get rooms => (_data['rooms']! as List<dynamic>).cast<Map<String, dynamic>>();
  List<Map<String, dynamic>> get deletions => (_data['deletions']! as List<dynamic>).cast<Map<String, dynamic>>();
  List<Map<String, dynamic>> get deletedRooms => (_data['deletedRooms']! as List<dynamic>).cast<Map<String, dynamic>>();
  String get deviceId => _data['deviceId']! as String;

  List<Map<String, dynamic>> get favorites => ((_data['favorites'] as List<dynamic>?) ?? []).cast<Map<String, dynamic>>();
  Map<String, dynamic> get roomPreferences => (_data['roomPreferences'] as Map<String, dynamic>?) ?? {};

  ChatDocument setRoomPreference(String roomId, {bool? pinned, String? title}) {
    final next = snapshot;
    final preferences = Map<String, dynamic>.from(roomPreferences);
    final value = Map<String, dynamic>.from((preferences[roomId] as Map<String, dynamic>?) ?? {});
    if (pinned != null) value['pinned'] = pinned;
    if (title != null) value['title'] = title;
    preferences[roomId] = value;
    next['roomPreferences'] = preferences;
    return ChatDocument._(next);
  }

  ChatDocument favoriteMessage(String roomId, String sourceTitle, Map<String, dynamic> message) {
    if (favorites.any((entry) => entry['sourceRoom'] == roomId && entry['sourceMessage'] == message['id'])) return this;
    final next = snapshot;
    final entries = favorites.map(copyJsonMap).toList();
    entries.add({
      'id': _allocate(next),
      'sourceRoom': roomId,
      'sourceMessage': message['id'],
      'sourceTitle': sourceTitle,
      'savedAt': DateTime.now().toUtc().toIso8601String(),
      'message': copyJsonMap(message),
    });
    next['favorites'] = entries;
    return ChatDocument._(next);
  }

  ChatDocument removeFavorite(String id) {
    final next = snapshot;
    next['favorites'] = favorites.where((entry) => entry['id'] != id).map(copyJsonMap).toList();
    return ChatDocument._(next);
  }

  List<Map<String, dynamic>> messages(String roomId) {
    final room = rooms.singleWhere((room) => room['id'] == roomId);
    final removed = deletions.where((event) => event['roomId'] == roomId).map((event) => event['messageId']).toSet();
    return (room['messages'] as List<dynamic>).cast<Map<String, dynamic>>().where((message) => !removed.contains(message['id'])).toList();
  }

  static String _allocate(Map<String, Object?> next) {
    final sequence = next['nextSequence']! as int;
    next['nextSequence'] = sequence + 1;
    return '${next['deviceId']}-$sequence';
  }

  ChatDocument send(String roomId, Map<String, Object?> content) {
    final next = snapshot;
    final room = (next['rooms']! as List<dynamic>).cast<Map<String, dynamic>>().singleWhere((room) => room['id'] == roomId);
    (room['messages'] as List<dynamic>).add({...content, 'id': _allocate(next), 'time': DateTime.now().toUtc().toIso8601String()});
    return ChatDocument._(next);
  }

  ChatDocument addRoom(String name, {List<String>? memberIds}) {
    final next = snapshot;
    (next['rooms']! as List<dynamic>).add({
      'id': _allocate(next),
      'name': name,
      'messages': <Object?>[],
      'memberIds': {...?memberIds, deviceId}.toList(),
    });
    return ChatDocument._(next);
  }

  ChatDocument deleteRoomForEveryone(String roomId) {
    if (deletedRooms.any((event) => event['roomId'] == roomId)) return this;
    final next = snapshot;
    final rooms = next['rooms']! as List<dynamic>;
    if (!rooms.any((room) => (room as Map<String, dynamic>)['id'] == roomId)) throw StateError('Room does not exist');
    final room = rooms.cast<Map<String, dynamic>>().singleWhere((room) => room['id'] == roomId);
    (next['deletedRooms']! as List<dynamic>).add({
      'id': _allocate(next),
      'roomId': roomId,
      'by': deviceId,
      'memberIds': List<String>.from(room['memberIds'] as List<dynamic>),
      'time': DateTime.now().toUtc().toIso8601String(),
    });
    rooms.removeWhere((room) => (room as Map<String, dynamic>)['id'] == roomId);
    (next['drafts'] as Map<String, dynamic>?)?.remove(roomId);
    return ChatDocument._(next);
  }

  ChatDocument removeRoomCopy(String roomId) {
    final next = snapshot;
    (next['rooms']! as List<dynamic>).cast<Map<String, dynamic>>().removeWhere((room) => room['id'] == roomId);
    (next['deletions']! as List<dynamic>).cast<Map<String, dynamic>>().removeWhere((event) => event['roomId'] == roomId);
    (next['drafts'] as Map<String, dynamic>?)?.remove(roomId);
    return ChatDocument._(next);
  }

  ChatDocument deleteForEveryone(String roomId, String messageId) {
    final next = snapshot;
    final room = (next['rooms']! as List<dynamic>).cast<Map<String, dynamic>>().singleWhere((room) => room['id'] == roomId);
    final removed = (next['deletions']! as List<dynamic>).cast<Map<String, dynamic>>();
    if (removed.any((event) => event['roomId'] == roomId && event['messageId'] == messageId)) return this;
    if (!(room['messages'] as List<dynamic>).any((message) => (message as Map<String, dynamic>)['id'] == messageId)) {
      throw StateError('Message does not exist in this room');
    }
    (next['deletions']! as List<dynamic>).add({
      'id': _allocate(next),
      'roomId': roomId,
      'messageId': messageId,
      'by': next['deviceId'],
      'time': DateTime.now().toUtc().toIso8601String(),
    });
    (room['messages'] as List<dynamic>).removeWhere((message) => (message as Map<String, dynamic>)['id'] == messageId);
    return ChatDocument._(next);
  }

  /// Integrates only the explicitly authorized room. The caller provides the
  /// already verified projection; this is NOT a network authentication API.
  ChatDocument mergeVerifiedRoom(ChatDocument remote, String roomId) {
    final next = snapshot;
    final roomDeletes = next['deletedRooms']! as List<dynamic>;
    final roomDeleteIds = roomDeletes.cast<Map<String, dynamic>>().map((event) => event['id']).toSet();
    for (final event in remote.deletedRooms.where((event) => event['roomId'] == roomId)) {
      if (roomDeleteIds.add(event['id'])) roomDeletes.add(copyJsonMap(event));
    }
    if (roomDeletes.any((event) => (event as Map<String, dynamic>)['roomId'] == roomId)) {
      (next['rooms']! as List<dynamic>).removeWhere((room) => (room as Map<String, dynamic>)['id'] == roomId);
      (next['drafts'] as Map<String, dynamic>?)?.remove(roomId);
      return ChatDocument._(next);
    }
    final local = (next['rooms']! as List<dynamic>).cast<Map<String, dynamic>>().singleWhere((room) => room['id'] == roomId);
    final source = remote.rooms.singleWhere((room) => room['id'] == roomId);
    final deleted = next['deletions']! as List<dynamic>;
    final ids = deleted.cast<Map<String, dynamic>>().map((event) => event['id']).toSet();
    for (final event in remote.deletions.where((event) => event['roomId'] == roomId)) {
      if (ids.add(event['id'])) deleted.add(copyJsonMap(event));
    }
    final tombstones = deleted.cast<Map<String, dynamic>>().where((event) => event['roomId'] == roomId).map((event) => event['messageId']).toSet();
    final messages = local['messages'] as List<dynamic>;
    final messageIds = messages.cast<Map<String, dynamic>>().map((message) => message['id']).toSet();
    for (final message in (source['messages'] as List<dynamic>).cast<Map<String, dynamic>>()) {
      if (!tombstones.contains(message['id']) && messageIds.add(message['id'])) messages.add(copyJsonMap(message));
    }
    messages.removeWhere((message) => tombstones.contains((message as Map<String, dynamic>)['id']));
    messages.sort((a, b) {
      final left = a as Map<String, dynamic>, right = b as Map<String, dynamic>;
      final time = (left['time'] as String).compareTo(right['time'] as String);
      return time == 0 ? (left['id'] as String).compareTo(right['id'] as String) : time;
    });
    return ChatDocument._(next);
  }
}
