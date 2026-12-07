import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'package:cryptography/cryptography.dart';
import 'json_values.dart';

/// Stable, domain-separated JSON for signatures. Keys are sorted recursively;
/// protocol data contains only strings, booleans, null and safe integers.
String canonicalJson(Object? value) {
  Object? ordered(Object? item) {
    if (item is Map) {
      final keys = item.keys.cast<String>().toList()..sort();
      return {for (final key in keys) key: ordered(item[key])};
    }
    if (item is List) return item.map(ordered).toList();
    if (item == null || item is String || item is bool) return item;
    if (item is int && item.abs() <= 9007199254740991) return item;
    throw const FormatException('Unsupported protocol value');
  }

  return jsonEncode(ordered(value));
}

List<int> secureRandomBytes(int count) {
  final random = Random.secure();
  return List.generate(count, (_) => random.nextInt(256));
}

String randomToken([int count = 24]) => base64UrlEncode(secureRandomBytes(count)).replaceAll('=', '');

class WireCrypto {
  static final cipher = AesGcm.with256bits();
  static final signing = Ed25519();
  static final exchange = X25519();
  static Future<String> pairCode(Map<String, dynamic> request) async {
    final digest = await Sha256().hash(utf8.encode(canonicalJson({'domain': 'LanChat/pair-code/v1', 'request': request})));
    final hex = digest.bytes.take(8).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join().toUpperCase();
    return [for (var i = 0; i < hex.length; i += 4) hex.substring(i, i + 4)].join(' ');
  }

  static Future<String> fingerprint(String encodedPublicKey) async {
    final bytes = base64Decode(encodedPublicKey);
    if (bytes.length != 32) throw const FormatException('Invalid public key');
    final hash = await Sha256().hash(bytes);
    return hash.bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }

  static Future<Map<String, dynamic>> seal(Object? body, List<int> key, String context) => runForLargeJson(body, () => _seal(body, key, context));

  static Future<Map<String, dynamic>> _seal(Object? body, List<int> key, String context) async {
    if (key.length != 32) throw const FormatException('Invalid key');
    final encrypted = await cipher.encrypt(utf8.encode(canonicalJson(body)), secretKey: SecretKey(key), aad: utf8.encode(context));
    return {'nonce': base64Encode(encrypted.nonce), 'body': base64Encode(encrypted.cipherText), 'mac': base64Encode(encrypted.mac.bytes)};
  }

  static Future<Map<String, dynamic>> open(Map<String, dynamic> box, List<int> key, String context) =>
      runForLargeJson(box, () => _open(box, key, context));

  static Future<Map<String, dynamic>> _open(Map<String, dynamic> box, List<int> key, String context) async {
    final nonce = base64Decode(box['nonce'] as String);
    final mac = base64Decode(box['mac'] as String);
    if (key.length != 32 || nonce.length != 12 || mac.length != 16) throw const FormatException('Invalid encrypted frame');
    final bytes = await cipher.decrypt(
      SecretBox(base64Decode(box['body'] as String), nonce: nonce, mac: Mac(mac)),
      secretKey: SecretKey(key),
      aad: utf8.encode(context),
    );
    return jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
  }

  static Future<bool> verify(String domain, Map<String, dynamic> body, String publicKey, String signature) async {
    try {
      return await runForLargeJson(
        body,
        () => signing.verify(
          utf8.encode(canonicalJson({'domain': domain, 'body': body})),
          signature: Signature(base64Decode(signature), publicKey: SimplePublicKey(base64Decode(publicKey), type: KeyPairType.ed25519)),
        ),
      );
    } catch (_) {
      return false;
    }
  }

  static Future<List<int>> pairKey(List<int> secret, SimpleKeyPair ephemeral, String remotePublicKey, String a, String b, String requestId) async {
    final remote = base64Decode(remotePublicKey);
    if (secret.length != 32 || remote.length != 32) throw const FormatException('Invalid key exchange');
    final shared = await (await exchange.sharedSecretKey(
      keyPair: ephemeral,
      remotePublicKey: SimplePublicKey(remote, type: KeyPairType.x25519),
    )).extractBytes();
    if (shared.every((byte) => byte == 0)) throw const FormatException('Invalid shared key');
    final ids = [a, b]..sort();
    final key = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: SecretKey(shared),
      nonce: secret,
      info: utf8.encode(canonicalJson({'domain': 'LanChat/pair/v1', 'devices': ids, 'requestId': requestId})),
    );
    return key.extractBytes();
  }
}

class DeviceIdentity {
  final SimpleKeyPair _keyPair;
  final String id;
  final String publicKey;
  final String name;
  DeviceIdentity._(this._keyPair, this.id, this.publicKey, this.name);
  static Future<DeviceIdentity> create(String name) async {
    final pair = await WireCrypto.signing.newKeyPair();
    final public = base64Encode((await pair.extractPublicKey()).bytes);
    return DeviceIdentity._(pair, await WireCrypto.fingerprint(public), public, name);
  }

  static Future<DeviceIdentity> restore(Map<String, dynamic> data, {String? name}) async {
    final pair = await WireCrypto.signing.newKeyPairFromSeed(base64Decode(data['seed'] as String));
    final public = base64Encode((await pair.extractPublicKey()).bytes);
    if (public != data['publicKey']) throw const FormatException('Identity key mismatch');
    return DeviceIdentity._(pair, await WireCrypto.fingerprint(public), public, name ?? data['name'] as String);
  }

  Future<String> sign(String domain, Map<String, dynamic> body) async {
    if (!isLargeJson(body)) return _sign(domain, body, _keyPair);
    return _signLarge(domain, body, await _keyPair.extractPrivateKeyBytes());
  }

  static Future<String> _signLarge(String domain, Map<String, dynamic> body, List<int> seed) => Isolate.run(() async {
    final key = await WireCrypto.signing.newKeyPairFromSeed(seed);
    return _sign(domain, body, key);
  });

  static Future<String> _sign(String domain, Map<String, dynamic> body, SimpleKeyPair key) async =>
      base64Encode((await WireCrypto.signing.sign(utf8.encode(canonicalJson({'domain': domain, 'body': body})), keyPair: key)).bytes);
  Future<Map<String, dynamic>> exportSecret() async => {
    'seed': base64Encode(await _keyPair.extractPrivateKeyBytes()),
    'publicKey': publicKey,
    'name': name,
  };
  Future<Map<String, dynamic>> profile() async {
    final body = <String, dynamic>{'id': id, 'publicKey': publicKey, 'name': name};
    return {...body, 'signature': await sign('LanChat/device/v1', body)};
  }

  static Future<bool> verifyProfile(Map<String, dynamic> profile) async {
    try {
      if ((profile['name'] as String).length > 80 || profile['id'] != await WireCrypto.fingerprint(profile['publicKey'] as String)) return false;
      return WireCrypto.verify(
        'LanChat/device/v1',
        {'id': profile['id'], 'publicKey': profile['publicKey'], 'name': profile['name']},
        profile['publicKey'] as String,
        profile['signature'] as String,
      );
    } catch (_) {
      return false;
    }
  }
}
