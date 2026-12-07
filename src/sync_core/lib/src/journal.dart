/// This module contains merge rules only. It provides neither cryptography nor
/// persistent storage. A transport must authenticate its peer independently.
void _identifier(String value) {
  if (!RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(value)) {
    throw ArgumentError.value(value, 'identifier', 'Expected 1–128 ASCII identifier characters');
  }
}

/// An encrypted, signed message awaiting verification. Its identity does not
/// depend on a device's wall clock, network address, or signing-service account.
class Envelope {
  final String roomId;
  final String authorId;
  final int sequence;
  final int epoch;
  final List<int> encryptedBody;
  final List<int> signature;

  Envelope({
    required this.roomId,
    required this.authorId,
    required this.sequence,
    required this.epoch,
    required List<int> encryptedBody,
    required List<int> signature,
  }) : encryptedBody = List.unmodifiable(encryptedBody),
       signature = List.unmodifiable(signature) {
    _identifier(roomId);
    _identifier(authorId);
    if (sequence < 1 || sequence > 9007199254740991 || epoch < 1 || epoch > 9007199254740991) {
      throw ArgumentError('Sequence and epoch must be positive safe integers');
    }
    if (encryptedBody.isEmpty || encryptedBody.length > 16 * 1024 * 1024 || signature.isEmpty || signature.length > 8192) {
      throw ArgumentError('Invalid envelope size');
    }
    if (encryptedBody.any((byte) => byte < 0 || byte > 255) || signature.any((byte) => byte < 0 || byte > 255)) {
      throw ArgumentError('Envelope data must contain bytes');
    }
  }

  String get id => '$roomId/$authorId/$sequence';

  bool sameContent(Envelope other) =>
      roomId == other.roomId &&
      authorId == other.authorId &&
      sequence == other.sequence &&
      epoch == other.epoch &&
      _sameBytes(encryptedBody, other.encryptedBody) &&
      _sameBytes(signature, other.signature);
}

bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Derived locally from an already authenticated membership/epoch history.
/// Never construct this directly from a peer's unverified JSON. A newer
/// generation invalidates an in-progress decision under an older grant.
class RoomGrant {
  final String roomId;
  final int generation;
  final Map<String, Set<int>> readableEpochsByDevice;

  RoomGrant({required this.roomId, required this.generation, required Map<String, Set<int>> readableEpochsByDevice})
    : readableEpochsByDevice = Map.unmodifiable(readableEpochsByDevice.map((device, epochs) => MapEntry(device, Set<int>.unmodifiable(epochs)))) {
    _identifier(roomId);
    for (final member in readableEpochsByDevice.keys) {
      _identifier(member);
    }
    if (generation < 1 || readableEpochsByDevice.values.any((epochs) => epochs.any((epoch) => epoch < 1))) {
      throw ArgumentError('Invalid grant generation or epoch');
    }
  }

  bool contains(String device) => readableEpochsByDevice.containsKey(device);
  bool canRead(String device, int epoch) => readableEpochsByDevice[device]?.contains(epoch) ?? false;
}

enum MergeResult { inserted, duplicate }

class SyncRejected implements Exception {
  final String reason;
  SyncRejected(this.reason);
  @override
  String toString() => 'SyncRejected: $reason';
}

/// Must verify the signature over ALL envelope fields, and the author's write
/// authority in the original membership epoch. A phone forwarding another
/// device's message must not become its author. No allow-all default exists.
typedef EnvelopeVerifier = Future<bool> Function(Envelope envelope);

/// In-memory append-only journal. A production adapter must commit an insert
/// durably before acknowledging it. This class intentionally offers no delete
/// or "replace with remote snapshot" operation.
class MessageJournal {
  final String localDeviceId;
  final EnvelopeVerifier verify;
  final Map<String, Envelope> _messages = {};
  final Map<String, RoomGrant> _grants = {};

  MessageJournal({required this.localDeviceId, required this.verify}) {
    _identifier(localDeviceId);
  }

  List<Envelope> get messages => List.unmodifiable(_messages.values);

  void applyVerifiedGrant(RoomGrant grant) {
    final existing = _grants[grant.roomId];
    if (existing != null && grant.generation <= existing.generation) {
      throw SyncRejected('Stale or repeated membership generation');
    }
    _grants[grant.roomId] = grant;
  }

  RoomGrant _requireGrant(String roomId, String peerId) {
    final grant = _grants[roomId];
    if (grant == null || !grant.contains(localDeviceId) || !grant.contains(peerId)) {
      throw SyncRejected('Device is not authorized for this room');
    }
    return grant;
  }

  Future<MergeResult> receive({required String authenticatedPeerId, required Envelope envelope}) async {
    final grant = _requireGrant(envelope.roomId, authenticatedPeerId);
    if (!grant.canRead(localDeviceId, envelope.epoch) || !grant.canRead(authenticatedPeerId, envelope.epoch)) {
      throw SyncRejected('History epoch is not authorized');
    }
    if (!await verify(envelope)) throw SyncRejected('Invalid signature or original author authority');
    // Cryptographic checks may await: membership can change in the meantime.
    final current = _requireGrant(envelope.roomId, authenticatedPeerId);
    if (!identical(grant, current)) throw SyncRejected('Membership changed during verification');
    final existing = _messages[envelope.id];
    if (existing != null) {
      if (!existing.sameContent(envelope)) throw SyncRejected('Conflicting content for the same message identity');
      return MergeResult.duplicate;
    }
    _messages[envelope.id] = envelope;
    return MergeResult.inserted;
  }

  /// Build one authorized room's missing set. A remote empty set only causes
  /// replay, never local deletion. Limits allow a caller to page transmission.
  List<Envelope> missingFor({required String authenticatedPeerId, required String roomId, required Set<String> remoteIds, int limit = 100}) {
    if (limit < 1 || limit > 1000) throw ArgumentError.value(limit, 'limit');
    final grant = _requireGrant(roomId, authenticatedPeerId);
    final eligible =
        _messages.values
            .where(
              (message) =>
                  message.roomId == roomId &&
                  grant.canRead(localDeviceId, message.epoch) &&
                  grant.canRead(authenticatedPeerId, message.epoch) &&
                  !remoteIds.contains(message.id),
            )
            .toList()
          ..sort((a, b) {
            final authorOrder = a.authorId.compareTo(b.authorId);
            return authorOrder == 0 ? a.sequence.compareTo(b.sequence) : authorOrder;
          });
    return List.unmodifiable(eligible.take(limit));
  }
}
