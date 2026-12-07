import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'attachment_store.dart';
import 'secure_replica.dart';
import 'chat_document.dart';
import 'json_values.dart';
import 'vault.dart';
import 'wire_crypto.dart';

/// Only literal private IPv4 addresses are accepted. No DNS, Internet relay,
/// certificate exception, or public endpoint is used by this transport.
bool isLanAddress(InternetAddress address, {bool allowLoopback = false}) {
  if (address.type != InternetAddressType.IPv4) return false;
  final b = address.rawAddress;
  return (allowLoopback && b[0] == 127) ||
      b[0] == 10 ||
      (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
      (b[0] == 192 && b[1] == 168) ||
      (b[0] == 169 && b[1] == 254);
}

typedef PairApproval = Future<bool> Function(Map<String, dynamic> profile);

class NearbyEndpoint {
  final List<String> addresses;
  final int port;
  const NearbyEndpoint(this.addresses, this.port);
}

class DeviceSession {
  final LocalVault vault;
  SecureReplica _replica;
  final bool allowLoopback;
  final bool _automatic;
  final AttachmentStore attachments;
  PairApproval? approvePair;
  HttpServer? _server;
  Timer? _timer;
  Future<void> _queue = Future.value();
  final _changes = StreamController<void>.broadcast();
  final _attachmentChanges = StreamController<void>.broadcast();
  final Map<(String, String, bool), AttachmentTransfer> _transfers = {};
  final Map<String, Future<void>> _attachmentJobs = {};
  final Set<String> _downloading = {};
  final Map<(String, String), SharedAttachment> _pendingReceipts = {};
  Timer? _transferNotification;
  final Map<String, String> peerStatus = {};
  final Map<String, Timer> _presence = {};
  final Set<String> _syncing = {};
  final Map<String, DateTime> _retryAfter = {};
  final Map<String, DateTime> _seen = {};
  final Set<HttpClient> _clients = {};
  final _nearbyId = 'nearby-${randomToken()}';
  final Map<String, DateTime> _nearbyRequests = {};
  Map<String, NearbyEndpoint> _nearbyEndpoints = {};
  Map<String, dynamic>? _invitation;
  bool _pairPending = false;
  bool _pairOutgoing = false;
  bool _closed = false;
  bool _syncPaused = false;
  int _requests = 0;
  String? networkError;
  List<String> addresses = [];
  DeviceSession._(this.vault, this._replica, this.allowLoopback, this._automatic)
    : attachments = AttachmentStore(Directory('${vault.file.path}.attachments'));

  Stream<void> get changes => _changes.stream;
  Stream<void> get attachmentChanges => _attachmentChanges.stream;
  Iterable<AttachmentTransfer> transfersFor(String attachmentId) => _transfers.values.where((transfer) => transfer.attachmentId == attachmentId);
  ChatDocument get document => _replica.document;
  String get deviceId => _replica.identity.id;
  String get deviceName => _replica.identity.name;
  int get port => _server?.port ?? 0;
  List<Map<String, dynamic>> get devices => _replica.deviceList;
  bool isPeerOnline(String id) => _presence[id]?.isActive ?? false;
  int get _pairMinute => DateTime.now().millisecondsSinceEpoch ~/ 60000;

  void updateNearbyEndpoints(Map<String, NearbyEndpoint> endpoints) {
    final previous = _nearbyEndpoints;
    _nearbyEndpoints = Map.of(endpoints);
    if (!_automatic || _syncPaused || _closed) return;
    for (final id in previous.keys.where((id) => !endpoints.containsKey(id) && isPeerOnline(id))) {
      unawaited(syncPeer(id));
    }
    for (final entry in endpoints.entries) {
      if (!_replica.peers.containsKey(entry.key)) continue;
      final old = previous[entry.key];
      if (old?.port != entry.value.port || !sameJson(old?.addresses, entry.value.addresses)) {
        _retryAfter.remove(entry.key);
        unawaited(syncPeer(entry.key));
      }
    }
  }

  static Future<DeviceSession> open(
    LocalVault vault,
    String name, {
    InternetAddress? bindAddress,
    int port = 53318,
    bool allowLoopback = false,
    bool autoSync = true,
    bool replaceName = false,
  }) async {
    final original = vault.snapshot;
    final replica = await SecureReplica.initialize(original, name, replaceName: replaceName);
    final initialized = replica.snapshot;
    final changed = !sameJson(original, initialized);
    if (changed) await vault.save(initialized);
    final session = DeviceSession._(vault, replica, allowLoopback, autoSync);
    await session.attachments.load();
    if (changed) session._discardRemovedAttachments(ChatDocument.fromSnapshot(original), replica.document);
    try {
      await session._listen(bindAddress ?? InternetAddress.anyIPv4, port);
      session._startPolling();
    } catch (_) {
      session.networkError = '无法启动局域网连接，请检查防火墙或端口。';
    }
    return session;
  }

  void _notify() {
    if (!_closed) _changes.add(null);
  }

  void _startPolling() {
    if (!_automatic || _syncPaused || _closed || _server == null || _timer != null) return;
    _timer = Timer.periodic(const Duration(seconds: 8), (_) => unawaited(_pollPeers()));
    unawaited(_pollPeers());
  }

  void setAutomaticSyncPaused(bool paused) {
    if (_closed || _syncPaused == paused) return;
    _syncPaused = paused;
    if (paused) {
      _timer?.cancel();
      _timer = null;
    } else {
      _retryAfter.clear();
      _startPolling();
    }
  }

  Future<void> _pollPeers() async {
    if (_closed || _syncPaused) return;
    final now = DateTime.now();
    final peers = _replica.peers.keys.where((peer) => !(_retryAfter[peer]?.isAfter(now) ?? false)).toList();
    await Future.wait(peers.map(syncPeer));
  }

  void _setPeerStatus(String peer, String status) {
    if (_closed) return;
    final wasOnline = isPeerOnline(peer);
    _presence.remove(peer)?.cancel();
    final online = status == '已连接' || status == '已同步';
    if (online) {
      _presence[peer] = Timer(const Duration(seconds: 24), () => _setPeerStatus(peer, '等待连接'));
    }
    if (status == '已连接' && peerStatus[peer] == '已同步') status = '已同步';
    if (peerStatus[peer] == status && wasOnline == online) return;
    peerStatus[peer] = status;
    _notify();
  }

  Future<T> _transaction<T>(Future<T> Function(SecureReplica next) action, {bool draftsOnly = false}) {
    final result = Completer<T>();
    _queue = _queue.then((_) async {
      try {
        if (_closed) throw StateError('Session closed');
        final next = _replica.fork();
        final value = await action(next);
        if (!next.sameContentAs(_replica)) {
          if (draftsOnly) {
            await vault.saveDrafts(next.document.drafts);
          } else {
            await vault.save(next.snapshot);
          }
          final previous = _replica;
          _replica = next;
          _discardRemovedAttachments(previous.document, next.document);
          _notify();
        }
        result.complete(value);
      } catch (error, stack) {
        result.completeError(error, stack);
      }
    });
    return result.future;
  }

  Map<String, AttachmentRef> _localAttachmentRefs(ChatDocument document) {
    final refs = <String, AttachmentRef>{};
    void add(Iterable<Map<String, dynamic>> items) {
      for (final item in items) {
        final ref = AttachmentRef.fromItem(item);
        if (ref != null) refs[ref.id] = ref;
      }
    }

    for (final room in document.rooms) {
      for (final message in document.messages(room['id'] as String)) {
        add(SecureReplica.attachmentItems(message));
      }
    }
    for (final value in document.drafts.values) {
      final draft = value as Map<String, dynamic>;
      add(((draft['attachments'] as List<dynamic>?) ?? []).cast<Map<String, dynamic>>());
    }
    for (final favorite in document.favorites) {
      add(SecureReplica.attachmentItems(favorite['message'] as Map<String, dynamic>));
    }
    return refs;
  }

  void _discardRemovedAttachments(ChatDocument previous, ChatDocument next) {
    final before = _localAttachmentRefs(previous);
    if (before.isEmpty) return;
    final after = _localAttachmentRefs(next);
    for (final entry in before.entries) {
      if (!after.containsKey(entry.key)) {
        unawaited(attachments.discard(entry.value).catchError((Object _) {}));
      }
    }
  }

  Future<void> mutate(ChatDocument Function(ChatDocument latest) action, {bool purgeRemovedCopies = false}) async {
    await _transaction((next) => next.prepareLocal(action(next.document), purgeRemovedCopies: purgeRemovedCopies));
  }

  Future<void> saveDrafts(Map<String, Object?> drafts) async {
    await _transaction((next) async {
      final rooms = next.document.rooms.map((r) => r['id']).toSet();
      next.document = next.document.withDrafts({
        for (final entry in drafts.entries)
          if (rooms.contains(entry.key)) entry.key: entry.value,
      });
    }, draftsOnly: true);
  }

  Future<void> _listen(InternetAddress bindAddress, int requestedPort) async {
    try {
      _server = await HttpServer.bind(bindAddress, requestedPort);
    } on SocketException {
      if (requestedPort == 0) rethrow;
      _server = await HttpServer.bind(bindAddress, 0);
    }
    _server!.listen((request) => unawaited(_handle(request)), onError: (_) {});
    await refreshLanAddresses();
  }

  Future<void> refreshLanAddresses() async {
    try {
      final interfaces = await NetworkInterface.list(type: InternetAddressType.IPv4, includeLoopback: allowLoopback);
      addresses = interfaces
          .expand((i) => i.addresses)
          .where((a) => isLanAddress(a, allowLoopback: allowLoopback))
          .map((a) => a.address)
          .toSet()
          .toList();
    } on SocketException {
      addresses = [];
    }
  }

  bool _allowed(String value) {
    final parsed = InternetAddress.tryParse(value);
    return parsed != null && isLanAddress(parsed, allowLoopback: allowLoopback);
  }

  Future<String> createInvitation() async {
    if (_server == null || _closed) throw StateError('LAN unavailable');
    await refreshLanAddresses();
    if (addresses.isEmpty) throw StateError('No private LAN address');
    _invitation = {
      'v': 1,
      'id': randomToken(),
      'secret': base64Encode(secureRandomBytes(32)),
      'profile': await _replica.identity.profile(),
      'addresses': addresses,
      'port': port,
      'expires': DateTime.now().toUtc().add(const Duration(minutes: 5)).millisecondsSinceEpoch,
    };
    return 'lanchat://pair/${base64UrlEncode(utf8.encode(jsonEncode(_invitation)))}';
  }

  Future<void> pair(String invitationText) => _outgoingPair(() => _pairInvitation(invitationText));

  Future<void> _outgoingPair(Future<void> Function() action) async {
    if (_closed || _pairPending || _pairOutgoing) throw StateError('Another pairing is in progress');
    _pairOutgoing = true;
    try {
      await action();
    } finally {
      _pairOutgoing = false;
    }
  }

  Future<void> _pairInvitation(String invitationText) async {
    final uri = Uri.parse(invitationText.trim());
    if (uri.scheme != 'lanchat' || uri.host != 'pair' || uri.pathSegments.length != 1 || invitationText.length > 16000)
      throw const FormatException('Invalid invitation');
    final invite = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(uri.pathSegments.single)))) as Map<String, dynamic>;
    final profile = invite['profile'] as Map<String, dynamic>;
    final secret = base64Decode(invite['secret'] as String);
    if (invite['v'] != 1 ||
        secret.length != 32 ||
        !await DeviceIdentity.verifyProfile(profile) ||
        profile['id'] == deviceId ||
        (invite['expires'] as int) < DateTime.now().toUtc().millisecondsSinceEpoch)
      throw const FormatException('Expired or invalid invitation');
    final hosts = (invite['addresses'] as List<dynamic>).cast<String>();
    if (hosts.isEmpty || hosts.length > 32 || hosts.any((host) => !_allowed(host))) throw const FormatException('Only LAN pairing is allowed');
    await _pairWith(invite, secret, hosts, invite['port'] as int);
  }

  Future<void> pairNearby(NearbyEndpoint endpoint, {String? expectedId, void Function(String, String)? onConfirm}) =>
      _outgoingPair(() => _pairNearby(endpoint, expectedId: expectedId, onConfirm: onConfirm));

  Future<void> _pairNearby(NearbyEndpoint endpoint, {String? expectedId, void Function(String, String)? onConfirm}) async {
    if (port == 0 || _closed) throw StateError('LAN unavailable');
    for (final host in endpoint.addresses.where(_allowed).toSet().take(8)) {
      Map<String, dynamic> target;
      try {
        target = await _post(host, endpoint.port, '/nearby', {}, limit: 4096, timeout: const Duration(seconds: 4));
      } on SocketException {
        continue;
      } on TimeoutException {
        continue;
      }
      final profile = target['profile'] as Map<String, dynamic>;
      if (target['id'] is! String ||
          !(target['id'] as String).startsWith('nearby-') ||
          profile['id'] == deviceId ||
          (expectedId != null && expectedId != profile['id']) ||
          !await DeviceIdentity.verifyProfile(profile)) {
        throw const FormatException('Nearby device identity mismatch');
      }
      await _pairWith(target, null, [host], endpoint.port, onConfirm: onConfirm);
      return;
    }
    throw const SocketException('Nearby device unreachable');
  }

  Future<void> _pairWith(
    Map<String, dynamic> invite,
    List<int>? secret,
    List<String> hosts,
    int targetPort, {
    void Function(String, String)? onConfirm,
  }) async {
    final profile = invite['profile'] as Map<String, dynamic>;
    final hostId = profile['id'] as String;
    final requestId = randomToken();
    final ephemeral = await WireCrypto.exchange.newKeyPair();
    final ephemeralPublic = base64Encode((await ephemeral.extractPublicKey()).bytes);
    await refreshLanAddresses();
    final proofBody = <String, dynamic>{
      'profile': await _replica.identity.profile(),
      'requestId': requestId,
      'addresses': addresses,
      'port': port,
      'inviteId': invite['id'],
      'hostId': hostId,
      'ephemeral': ephemeralPublic,
    };
    final signed = {...proofBody, 'proof': await _replica.identity.sign('LanChat/pair-request/v1', proofBody)};
    final payload = secret == null ? {'body': signed} : {'box': await WireCrypto.seal(signed, secret, 'LanChat/pair/request/${invite['id']}')};
    if (onConfirm != null) {
      onConfirm(profile['name'] as String, await WireCrypto.pairCode(proofBody));
    }
    Map<String, dynamic>? reply;
    String? reached;
    for (final host in hosts) {
      try {
        reply = await _post(host, targetPort, '/pair', {'invite': invite['id'], ...payload}, limit: 32000);
        reached = host;
        break;
      } on SocketException {
        continue;
      } on TimeoutException {
        continue;
      }
    }
    if (reply == null) throw StateError('Device unreachable');
    final opened = secret == null
        ? reply['body'] as Map<String, dynamic>
        : await WireCrypto.open(reply['box'] as Map<String, dynamic>, secret, 'LanChat/pair/response/${invite['id']}');
    final responseProof = {...opened}..remove('proof');
    if (opened['requestId'] != requestId ||
        opened['inviteId'] != invite['id'] ||
        opened['peerId'] != deviceId ||
        opened['clientEphemeral'] != ephemeralPublic ||
        canonicalJson(opened['profile']) != canonicalJson(profile) ||
        !await WireCrypto.verify('LanChat/pair-response/v1', responseProof, profile['publicKey'] as String, opened['proof'] as String))
      throw const FormatException('Pairing identity mismatch');
    final key = await WireCrypto.pairKey(secret ?? Uint8List(32), ephemeral, opened['ephemeral'] as String, deviceId, hostId, requestId);
    await _transaction((next) => next.trustPeer(profile, key, [reached!, ...hosts.where((h) => h != reached)], targetPort));
    _setPeerStatus(hostId, '已连接');
    await syncPeer(hostId);
  }

  Future<Map<String, dynamic>> _read(Stream<List<int>> stream, {int limit = 64 * 1024 * 1024}) async {
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in stream.timeout(const Duration(seconds: 15))) {
      if (bytes.length + chunk.length > limit) throw const FormatException('Frame too large');
      bytes.add(chunk);
    }
    return _decodeFrame(bytes.takeBytes());
  }

  static Future<Map<String, dynamic>> _decodeFrame(Uint8List bytes) async {
    Map<String, dynamic> decode() => jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    return bytes.length >= largeJsonBytes ? Isolate.run(decode) : decode();
  }

  static Future<List<int>> _encodeFrame(Map<String, dynamic> frame) => runForLargeJson(frame, () => utf8.encode(jsonEncode(frame)));

  Future<Map<String, dynamic>> _post(
    String host,
    int port,
    String path,
    Map<String, dynamic> data, {
    int limit = 64 * 1024 * 1024,
    Duration timeout = const Duration(seconds: 40),
  }) async {
    if (!_allowed(host) || port < 1 || port > 65535 || _closed) throw const FormatException('Invalid private endpoint');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 2)
      ..findProxy = (_) => 'DIRECT';
    _clients.add(client);
    try {
      return await (() async {
        final request = await client.postUrl(Uri(scheme: 'http', host: host, port: port, path: path));
        request.followRedirects = false;
        request.headers.contentType = ContentType.json;
        if (data['from'] is String) request.headers.set('x-lanchat-peer', data['from'] as String);
        request.add(await _encodeFrame(data));
        final response = await request.close();
        if (response.statusCode != 200) throw const HttpException('Peer rejected request');
        return _read(response, limit: limit);
      })().timeout(timeout);
    } finally {
      client.close(force: true);
      _clients.remove(client);
    }
  }

  Future<void> _handle(HttpRequest request) async {
    if (_closed ||
        _requests >= 4 ||
        request.method != 'POST' ||
        request.connectionInfo == null ||
        !isLanAddress(request.connectionInfo!.remoteAddress, allowLoopback: allowLoopback)) {
      request.response.statusCode = 403;
      await request.response.close();
      return;
    }
    _requests++;
    try {
      Map<String, dynamic> response;
      if (request.uri.path == '/pair') {
        response = await _acceptPair(await _read(request, limit: 32000), request.connectionInfo!.remoteAddress.address);
      } else if (request.uri.path == '/nearby') {
        await _read(request, limit: 128);
        response = {'id': '$_nearbyId-$_pairMinute', 'profile': await _replica.identity.profile()};
      } else if (request.uri.path == '/attachment' || request.uri.path == '/attachment-receipt') {
        if (!_replica.peers.containsKey(request.headers.value('x-lanchat-peer'))) throw const FormatException('Unpaired endpoint');
        await _handleAttachmentRequest(request);
        return;
      } else if (request.uri.path == '/manifest' || request.uri.path == '/exchange') {
        if (!_replica.peers.containsKey(request.headers.value('x-lanchat-peer'))) throw const FormatException('Unpaired endpoint');
        response = await _acceptExchange(await _read(request), request.uri.path, request.connectionInfo!.remoteAddress.address);
      } else {
        throw const FormatException('Unknown endpoint');
      }
      request.response.headers.contentType = ContentType.json;
      request.response.add(await _encodeFrame(response));
    } catch (_) {
      request.response.statusCode = 400;
    } finally {
      _requests--;
      try {
        await request.response.close();
      } catch (_) {
        /* Lock may have closed the socket. */
      }
    }
  }

  Future<Map<String, dynamic>> _acceptPair(Map<String, dynamic> request, String source) async {
    final minute = _pairMinute;
    final nearby = request['invite'] == '$_nearbyId-$minute' || request['invite'] == '$_nearbyId-${minute - 1}';
    final invite = _invitation;
    if (_pairPending ||
        _pairOutgoing ||
        (!nearby &&
            (invite == null || request['invite'] != invite['id'] || (invite['expires'] as int) < DateTime.now().toUtc().millisecondsSinceEpoch)))
      throw const FormatException('No matching invitation');
    final inviteId = request['invite'] as String;
    final secret = nearby ? null : base64Decode(invite!['secret'] as String);
    final body = secret == null
        ? request['body'] as Map<String, dynamic>
        : await WireCrypto.open(request['box'] as Map<String, dynamic>, secret, 'LanChat/pair/request/$inviteId');
    final profile = body['profile'] as Map<String, dynamic>;
    final proofBody = {...body}..remove('proof');
    if (!await DeviceIdentity.verifyProfile(profile) ||
        profile['id'] == deviceId ||
        body['inviteId'] != inviteId ||
        body['hostId'] != deviceId ||
        (body['requestId'] as String).length > 100 ||
        base64Decode(body['ephemeral'] as String).length != 32 ||
        !await WireCrypto.verify('LanChat/pair-request/v1', proofBody, profile['publicKey'] as String, body['proof'] as String))
      throw const FormatException('Invalid pairing identity');
    final endpoints = (body['addresses'] as List<dynamic>).cast<String>();
    final listenPort = body['port'] as int;
    if (endpoints.length > 32 || endpoints.any((a) => !_allowed(a)) || listenPort < 1 || listenPort > 65535)
      throw const FormatException('Invalid private endpoint');
    if (_pairPending || _pairOutgoing || _closed) throw StateError('Another request is pending');
    if (nearby) {
      final now = DateTime.now();
      _nearbyRequests.removeWhere((_, seenAt) => now.difference(seenAt) > const Duration(minutes: 5));
      final id = body['requestId'] as String;
      final lastRequest = _nearbyRequests['address/$source'];
      if (_nearbyRequests.length >= 512 ||
          _nearbyRequests.containsKey(id) ||
          (lastRequest != null && now.difference(lastRequest) < const Duration(seconds: 2))) {
        throw StateError('Repeated pairing request');
      }
      _nearbyRequests[id] = now;
      _nearbyRequests['address/$source'] = now;
    }
    _pairPending = true;
    try {
      final prompt = nearby ? {...profile, 'pairCode': await WireCrypto.pairCode(proofBody)} : profile;
      if (!(await (approvePair?.call(prompt) ?? Future.value(false)).timeout(const Duration(seconds: 30)))) throw StateError('Pairing not approved');
      if ((!nearby && _invitation != invite) || _closed) throw StateError('Invitation cancelled');
      final ephemeral = await WireCrypto.exchange.newKeyPair();
      final key = await WireCrypto.pairKey(
        secret ?? Uint8List(32),
        ephemeral,
        body['ephemeral'] as String,
        deviceId,
        profile['id'] as String,
        body['requestId'] as String,
      );
      final responseBody = <String, dynamic>{
        'profile': await _replica.identity.profile(),
        'requestId': body['requestId'],
        'inviteId': inviteId,
        'peerId': profile['id'],
        'clientEphemeral': body['ephemeral'],
        'ephemeral': base64Encode((await ephemeral.extractPublicKey()).bytes),
      };
      await _transaction((next) => next.trustPeer(profile, key, [source, ...endpoints.where((a) => a != source)], listenPort));
      _setPeerStatus(profile['id'] as String, '已连接');
      if (!nearby) _invitation = null;
      final signed = {...responseBody, 'proof': await _replica.identity.sign('LanChat/pair-response/v1', responseBody)};
      return secret == null ? {'body': signed} : {'box': await WireCrypto.seal(signed, secret, 'LanChat/pair/response/$inviteId')};
    } finally {
      _pairPending = false;
    }
  }

  String _context(String path, String direction, String from, String to, String id) => 'LanChat/frame/v1/$path/$direction/$from/$to/$id';

  void _rememberFrame(String peer, String id) {
    final now = DateTime.now();
    _seen.removeWhere((_, time) => now.difference(time) > const Duration(minutes: 5));
    final frame = '$peer/$id';
    if (_seen.containsKey(frame)) throw const FormatException('Repeated frame');
    if (_seen.length >= 4096) _seen.remove(_seen.keys.first);
    _seen[frame] = now;
  }

  Future<Map<String, dynamic>> _acceptExchange(Map<String, dynamic> request, String path, String source) async {
    final peer = request['from'] as String, id = request['id'] as String;
    if (id.length > 100 || request['to'] != deviceId || !_replica.peers.containsKey(peer)) throw const FormatException('Unknown paired device');
    final key = base64Decode((_replica.peers[peer] as Map<String, dynamic>)['key'] as String);
    final body = await WireCrypto.open(request['box'] as Map<String, dynamic>, key, _context(path, 'request', peer, deviceId, id));
    _rememberFrame(peer, id);
    final response = await _transaction((next) async {
      await next.importFromPeer(peer, body['packet'] as Map<String, dynamic>);
      final listenPort = body['port'] as int;
      if (listenPort < 1 || listenPort > 65535) throw const FormatException('Invalid port');
      final entry = next.peers[peer] as Map<String, dynamic>;
      entry['addresses'] = [source, ...(entry['addresses'] as List<dynamic>).where((a) => a != source).take(7)];
      entry['port'] = listenPort;
      return next.exportForPeer(
        peer,
        remoteInventory: (body['packet'] as Map<String, dynamic>)['inventory'] as Map<String, dynamic>,
        includeRecords: path == '/exchange',
      );
    });
    _retryAfter.remove(peer);
    _setPeerStatus(peer, '已连接');
    _queueAttachmentFetch(peer);
    return {
      'box': await WireCrypto.seal({'packet': response}, key, _context(path, 'response', deviceId, peer, id)),
    };
  }

  Future<Map<String, dynamic>> _exchange(String peer, String path, Map<String, dynamic> packet) async {
    final entry = _replica.peers[peer] as Map<String, dynamic>;
    final key = base64Decode(entry['key'] as String), id = randomToken();
    final frame = {
      'from': deviceId,
      'to': peer,
      'id': id,
      'box': await WireCrypto.seal({'packet': packet, 'port': port}, key, _context(path, 'request', deviceId, peer, id)),
    };
    for (final (host, targetPort) in _peerEndpoints(peer)) {
      try {
        final response = await _post(host, targetPort, path, frame);
        final opened = await WireCrypto.open(response['box'] as Map<String, dynamic>, key, _context(path, 'response', peer, deviceId, id));
        return opened['packet'] as Map<String, dynamic>;
      } on SocketException {
        continue;
      } on TimeoutException {
        continue;
      } on HttpException {
        continue;
      }
    }
    throw const SocketException('Paired device offline');
  }

  Future<void> syncPeer(String peer) async {
    if (_closed || _server == null || !_syncing.add(peer)) return;
    try {
      final manifest = await _replica.exportForPeer(peer, includeRecords: false);
      final remote = await _exchange(peer, '/manifest', manifest);
      final delta = await _transaction((next) async {
        await next.importFromPeer(peer, remote);
        final remoteInventory = remote['inventory'] as Map<String, dynamic>;
        final localInventory = next.inventoryFor(peer);
        if (!_hasMissingRecords(localInventory, remoteInventory) && !_hasMissingRecords(remoteInventory, localInventory)) return null;
        return next.exportForPeer(peer, remoteInventory: remoteInventory);
      });
      if (delta != null) {
        final response = await _exchange(peer, '/exchange', delta);
        await _transaction((next) => next.importFromPeer(peer, response));
      }
      _retryAfter.remove(peer);
      _setPeerStatus(peer, '已同步');
      _queueAttachmentFetch(peer);
    } catch (_) {
      if (!_closed) {
        _retryAfter[peer] = DateTime.now().add(const Duration(seconds: 32));
        _setPeerStatus(peer, '等待连接');
      }
    } finally {
      _syncing.remove(peer);
    }
  }

  static bool _hasMissingRecords(Map<String, dynamic> advertised, Map<String, dynamic> known) {
    for (final entry in advertised.entries) {
      final existing = ((known[entry.key] as List<dynamic>?) ?? []).toSet();
      if ((entry.value as List<dynamic>).any((id) => !existing.contains(id))) return true;
    }
    return false;
  }

  Set<(String, int)> _peerEndpoints(String peer) {
    final nearby = _nearbyEndpoints[peer];
    final entry = _replica.peers[peer] as Map<String, dynamic>;
    return {
      if (nearby != null)
        for (final host in nearby.addresses.where(_allowed)) (host, nearby.port),
      for (final host in (entry['addresses'] as List<dynamic>).cast<String>().where(_allowed)) (host, entry['port'] as int),
    };
  }

  void _track(AttachmentRef ref, String peer, bool receiving, int bytes, AttachmentTransferState state) {
    if (_closed) return;
    final key = (ref.id, peer, receiving);
    if (!receiving && state == AttachmentTransferState.verifying && _transfers[key]?.state == AttachmentTransferState.complete) return;
    _transfers[key] = AttachmentTransfer(ref.id, peer, receiving, bytes, state);
    if (state == AttachmentTransferState.complete || state == AttachmentTransferState.failed) {
      _attachmentChanges.add(null);
    } else {
      _transferNotification ??= Timer(const Duration(milliseconds: 100), () {
        _transferNotification = null;
        if (!_closed) _attachmentChanges.add(null);
      });
    }
  }

  Future<Map<String, dynamic>> _attachmentFrame(String peer, String path, SharedAttachment item) async {
    final entry = _replica.peers[peer] as Map<String, dynamic>;
    final requestId = randomToken();
    final body = {'room': item.roomId, 'message': item.messageId, 'attachment': item.ref.id};
    return {
      'from': deviceId,
      'to': peer,
      'id': requestId,
      'box': await WireCrypto.seal(body, base64Decode(entry['key'] as String), _context(path, 'request', deviceId, peer, requestId)),
    };
  }

  Future<void> _handleAttachmentRequest(HttpRequest request) async {
    final frame = await _read(request, limit: 8192);
    final peer = frame['from'] as String;
    final id = frame['id'] as String;
    final path = request.uri.path;
    if (frame['to'] != deviceId || id.length > 100 || peer != request.headers.value('x-lanchat-peer')) {
      throw const FormatException('Invalid attachment endpoint');
    }
    final entry = _replica.peers[peer] as Map<String, dynamic>;
    final key = base64Decode(entry['key'] as String);
    final body = await WireCrypto.open(frame['box'] as Map<String, dynamic>, key, _context(path, 'request', peer, deviceId, id));
    _rememberFrame(peer, id);
    final match = _replica
        .sharedAttachments(peer)
        .where((item) => item.roomId == body['room'] && item.messageId == body['message'] && item.ref.id == body['attachment'])
        .firstOrNull;
    if (match == null || !attachments.has(match.ref)) {
      request.response.statusCode = HttpStatus.notFound;
      return;
    }
    final ref = match.ref;
    if (path == '/attachment-receipt') {
      _track(ref, peer, false, ref.size, AttachmentTransferState.complete);
      request.response.headers.contentType = ContentType.json;
      request.response.add(
        await _encodeFrame({
          'box': await WireCrypto.seal({'accepted': true}, key, _context(path, 'response', deviceId, peer, id)),
        }),
      );
      return;
    }
    final file = attachments.ciphertext(ref);
    final length = await file.length();
    request.response.headers.contentType = ContentType.binary;
    request.response.contentLength = length;
    var sent = 0;
    int transferredBytes() => ((sent / length) * ref.size).round().clamp(0, ref.size);
    _track(ref, peer, false, 0, AttachmentTransferState.transferring);
    try {
      await request.response.addStream(
        file.openRead().map((chunk) {
          sent += chunk.length;
          _track(ref, peer, false, transferredBytes(), AttachmentTransferState.transferring);
          return chunk;
        }),
      );
      _track(ref, peer, false, ref.size, AttachmentTransferState.verifying);
    } catch (_) {
      _track(ref, peer, false, transferredBytes(), AttachmentTransferState.failed);
    }
  }

  void _queueAttachmentFetch(String peer) {
    if (_closed || _syncPaused || _attachmentJobs.containsKey(peer)) return;
    _attachmentJobs[peer] = _fetchAttachments(peer).whenComplete(() {
      _attachmentJobs.remove(peer);
    });
  }

  Future<void> _fetchAttachments(String peer) async {
    for (final item in _replica.sharedAttachments(peer).toList()) {
      if (_closed || _syncPaused) return;
      final ref = item.ref;
      final receipt = (peer, ref.id);
      if (attachments.has(ref)) {
        if (_pendingReceipts.containsKey(receipt)) await _sendAttachmentReceipt(peer, item);
        continue;
      }
      if (!_downloading.add(ref.id)) continue;
      try {
        await _downloadAttachment(peer, item);
        if (!_localAttachmentRefs(document).containsKey(ref.id)) {
          await attachments.discard(ref);
          continue;
        }
        _track(ref, peer, true, ref.size, AttachmentTransferState.complete);
        _pendingReceipts[receipt] = item;
        await _sendAttachmentReceipt(peer, item);
      } catch (_) {
        final previous = _transfers[(ref.id, peer, true)];
        _track(ref, peer, true, previous?.bytes ?? 0, AttachmentTransferState.failed);
      } finally {
        _downloading.remove(ref.id);
      }
    }
  }

  Future<void> _sendAttachmentReceipt(String peer, SharedAttachment item) async {
    try {
      const path = '/attachment-receipt';
      final entry = _replica.peers[peer] as Map<String, dynamic>;
      final key = base64Decode(entry['key'] as String);
      for (final (host, targetPort) in _peerEndpoints(peer)) {
        try {
          final frame = await _attachmentFrame(peer, path, item);
          final response = await _post(host, targetPort, path, frame, limit: 1024, timeout: const Duration(seconds: 4));
          final opened = await WireCrypto.open(
            response['box'] as Map<String, dynamic>,
            key,
            _context(path, 'response', peer, deviceId, frame['id'] as String),
          );
          if (opened['accepted'] != true) continue;
          _pendingReceipts.remove((peer, item.ref.id));
          return;
        } catch (_) {
          if (_closed) return;
        }
      }
    } catch (_) {
      // Retry after the next authenticated synchronization.
    }
  }

  Future<void> _downloadAttachment(String peer, SharedAttachment item) async {
    const path = '/attachment';
    final ref = item.ref;
    for (final (host, targetPort) in _peerEndpoints(peer)) {
      if (_closed) throw StateError('Session closed');
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 2)
        ..findProxy = (_) => 'DIRECT';
      _clients.add(client);
      try {
        final request = await client.postUrl(Uri(scheme: 'http', host: host, port: targetPort, path: path));
        final frame = await _attachmentFrame(peer, path, item);
        request.followRedirects = false;
        request.headers.contentType = ContentType.json;
        request.headers.set('x-lanchat-peer', deviceId);
        request.add(await _encodeFrame(frame));
        final response = await request.close().timeout(const Duration(seconds: 8));
        if (response.statusCode != HttpStatus.ok) continue;
        _track(ref, peer, true, 0, AttachmentTransferState.transferring);
        await attachments.receive(
          ref,
          response.timeout(const Duration(seconds: 30)),
          onBytes: (bytes) => _track(ref, peer, true, bytes, AttachmentTransferState.transferring),
        );
        return;
      } on SocketException {
        continue;
      } on TimeoutException {
        continue;
      } finally {
        client.close(force: true);
        _clients.remove(client);
      }
    }
    throw const SocketException('Attachment is not available from this device');
  }

  Future<void> syncNow() async {
    await Future.wait(_replica.peers.keys.toList().map(syncPeer));
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _timer?.cancel();
    for (final timer in _presence.values) {
      timer.cancel();
    }
    _presence.clear();
    _transferNotification?.cancel();
    _invitation = null;
    for (final client in _clients.toList()) {
      client.close(force: true);
    }
    await _server?.close(force: true);
    await Future.wait(_attachmentJobs.values.toList());
    await _queue;
    await _attachmentChanges.close();
    await _changes.close();
  }
}
