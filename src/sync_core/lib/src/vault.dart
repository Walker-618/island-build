import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'json_values.dart';

/// Password-protected snapshot store for the first local-only client.
/// This is deliberately separate from per-room network keys.
class LocalVault {
  static const iterations = 600000;
  static const maxFileBytes = 32 * 1024 * 1024;
  static final _cipher = AesGcm.with256bits();
  static final _kdf = Pbkdf2(macAlgorithm: Hmac.sha256(), iterations: iterations, bits: 256);
  static final _aad = utf8.encode('LanChat/local-vault/v1/aes256gcm/pbkdf2sha256/600000');

  final File file;
  List<int> _salt;
  SecretBox _wrappedKey;
  SecretKey? _dataKey;
  final RandomAccessFile _lockFile;
  Map<String, Object?> _snapshot;
  String _revision;
  bool _closed = false;
  bool _closing = false;
  Future<void> _pending = Future.value();
  Future<void>? _closeFuture;

  LocalVault._(this.file, this._salt, this._wrappedKey, this._dataKey, this._snapshot, this._revision, this._lockFile);

  Map<String, Object?> get snapshot => copyJsonMap(_snapshot);

  static List<int> _random(int length) {
    final random = Random.secure();
    return List.generate(length, (_) => random.nextInt(256));
  }

  static Future<LocalVault> _locked(File file, Future<LocalVault> Function(RandomAccessFile lockFile) action) async {
    await file.parent.create(recursive: true);
    final handle = await File('${file.path}.lock').open(mode: FileMode.append);
    try {
      await handle.lock(FileLock.exclusive);
      return await action(handle);
    } catch (_) {
      await handle.close();
      rethrow;
    }
  }

  static Future<LocalVault> create(File file, String password, Map<String, Object?> snapshot) => _locked(file, (lockFile) async {
    if (password.isEmpty) throw ArgumentError('Password cannot be empty');
    if (await file.exists()) throw StateError('Vault already exists');
    final salt = _random(16);
    final (dataKey, wrappedKey) = await _makeKeys(password, salt);
    final vault = LocalVault._(file, salt, wrappedKey, dataKey, {}, '', lockFile);
    await vault.save(snapshot);
    return vault;
  });

  static Future<LocalVault> open(File file, String password) => _locked(file, (lockFile) async {
    final (salt, wrappedKey, dataKey, snapshot, revision) = await _readSnapshot(file.path, password);
    return LocalVault._(file, salt, wrappedKey, dataKey, snapshot, revision, lockFile);
  });

  static Future<(SecretKey, SecretBox)> _makeKeys(String password, List<int> salt) => Isolate.run(() async {
    final wrappingKey = await _kdf.deriveKeyFromPassword(password: password, nonce: salt);
    final dataKey = await _cipher.newSecretKey();
    final wrappedKey = await _cipher.encrypt(await dataKey.extractBytes(), secretKey: wrappingKey, aad: _aad);
    return (dataKey, wrappedKey);
  });

  static Future<(List<int>, SecretBox, SecretKey, Map<String, Object?>, String)> _readSnapshot(String path, String password) => Isolate.run(() async {
    final file = File(path);
    if (await file.length() > maxFileBytes) throw const FormatException('Vault exceeds size limit');
    final document = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    if (document['version'] != 1 || document['kdf'] != 'pbkdf2-sha256' || document['iterations'] != iterations) {
      throw const FormatException('Unsupported vault format');
    }
    final salt = base64Decode(document['salt'] as String);
    if (salt.length != 16) throw const FormatException('Invalid salt');
    final wrappingKey = await _kdf.deriveKeyFromPassword(password: password, nonce: salt);
    final wrappedKey = _decodeBox(document['wrappedKey']);
    final dataKeyBytes = await _cipher.decrypt(wrappedKey, secretKey: wrappingKey, aad: _aad);
    final dataKey = SecretKey(dataKeyBytes);
    final payload = _decodeBox(document['payload']);
    final clear = await _cipher.decrypt(payload, secretKey: dataKey, aad: _aad);
    final snapshot = jsonDecode(utf8.decode(clear)) as Map<String, Object?>;
    final revision = base64Encode(payload.nonce);
    final drafts = await _readDrafts(File('$path.drafts'), dataKey, revision);
    if (drafts != null) snapshot['drafts'] = drafts;
    return (salt, wrappedKey, dataKey, snapshot, revision);
  });

  static List<int> _draftAad(String revision) => utf8.encode('LanChat/local-drafts/v1/$revision');

  static Future<Map<String, Object?>?> _readDrafts(File file, SecretKey key, String revision) async {
    try {
      if (!await file.exists() || await file.length() > maxFileBytes) return null;
      final record = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      if (record['revision'] != revision) return null;
      final clear = await _cipher.decrypt(_decodeBox(record['payload']), secretKey: key, aad: _draftAad(revision));
      return jsonDecode(utf8.decode(clear)) as Map<String, Object?>;
    } catch (_) {
      // A damaged draft sidecar must not make the conversation vault unusable.
      return null;
    }
  }

  static SecretBox _decodeBox(Object? raw) {
    final map = raw as Map<String, dynamic>;
    final nonce = base64Decode(map['nonce'] as String);
    final mac = base64Decode(map['mac'] as String);
    if (nonce.length != 12 || mac.length != 16) throw const FormatException('Invalid authenticated box');
    return SecretBox(base64Decode(map['body'] as String), nonce: nonce, mac: Mac(mac));
  }

  static Map<String, String> _encodeBox(SecretBox box) => {
    'nonce': base64Encode(box.nonce),
    'body': base64Encode(box.cipherText),
    'mac': base64Encode(box.mac.bytes),
  };

  /// The caller receives success only after encrypted bytes are flushed and
  /// renamed into place. Failed writes never publish a new in-memory snapshot.
  Future<void> save(Map<String, Object?> next) {
    final immutableCopy = copyJsonMap(next);
    return _enqueue(() async {
      final (encoded, revision) = await _encodeSnapshot(immutableCopy, await _dataKey!.extractBytes(), _salt, _encodeBox(_wrappedKey));
      await _writeAtomically(file, encoded);
      _snapshot = immutableCopy;
      _revision = revision;
    });
  }

  Future<void> saveDrafts(Map<String, Object?> drafts) {
    final immutableCopy = copyJsonMap(drafts);
    return _enqueue(() async {
      if (sameJson(_snapshot['drafts'], immutableCopy)) return;
      final encoded = await _encodeDrafts(immutableCopy, await _dataKey!.extractBytes(), _revision);
      await _writeAtomically(File('${file.path}.drafts'), encoded);
      _snapshot = {..._snapshot, 'drafts': immutableCopy};
    });
  }

  Future<void> changePassword(String currentPassword, String newPassword) {
    if (newPassword.isEmpty) throw ArgumentError('Password cannot be empty');
    return _enqueue(() async {
      final newSalt = _random(16);
      final wrapped = await _rewrapKey(currentPassword, newPassword, _salt, newSalt, _wrappedKey);
      final (encoded, revision) = await _encodeSnapshot(_snapshot, await _dataKey!.extractBytes(), newSalt, _encodeBox(wrapped));
      await _writeAtomically(file, encoded);
      _salt = newSalt;
      _wrappedKey = wrapped;
      _revision = revision;
    });
  }

  static Future<SecretBox> _rewrapKey(String current, String replacement, List<int> salt, List<int> newSalt, SecretBox wrapped) =>
      Isolate.run(() async {
        final oldKey = await _kdf.deriveKeyFromPassword(password: current, nonce: salt);
        final bytes = await _cipher.decrypt(wrapped, secretKey: oldKey, aad: _aad);
        final newKey = await _kdf.deriveKeyFromPassword(password: replacement, nonce: newSalt);
        return _cipher.encrypt(bytes, secretKey: newKey, aad: _aad);
      });

  Future<void> _enqueue(Future<void> Function() write) {
    if (_closed || _closing) throw StateError('Vault is locked');
    final operation = _pending.then((_) => write());
    _pending = operation.then<void>((_) {}, onError: (Object error, StackTrace stack) {});
    return operation;
  }

  static Future<void> _writeAtomically(File file, Uint8List encoded) async {
    if (encoded.length > maxFileBytes) throw StateError('Vault exceeds size limit');
    await file.parent.create(recursive: true);
    final temporary = File('${file.path}.next');
    await temporary.writeAsBytes(encoded, flush: true);
    await temporary.rename(file.path);
  }

  static Future<Uint8List> _encodeDrafts(Map<String, Object?> drafts, List<int> key, String revision) => runForLargeJson(drafts, () async {
    final payload = await _cipher.encrypt(utf8.encode(jsonEncode(drafts)), secretKey: SecretKey(key), aad: _draftAad(revision));
    return utf8.encode(jsonEncode({'revision': revision, 'payload': _encodeBox(payload)}));
  });

  static Future<(Uint8List, String)> _encodeSnapshot(Map<String, Object?> snapshot, List<int> key, List<int> salt, Map<String, String> wrappedKey) =>
      Isolate.run(() async {
        final payload = await _cipher.encrypt(utf8.encode(jsonEncode(snapshot)), secretKey: SecretKey(key), aad: _aad);
        final encoded = utf8.encode(
          jsonEncode({
            'version': 1,
            'kdf': 'pbkdf2-sha256',
            'iterations': iterations,
            'salt': base64Encode(salt),
            'wrappedKey': wrappedKey,
            'payload': _encodeBox(payload),
          }),
        );
        // A sidecar anchored to the previous snapshot must never restore a sent draft.
        return (encoded, base64Encode(payload.nonce));
      });

  /// Wait for writes before closing; this removes application references but
  /// does not claim guaranteed memory zeroization in the managed runtime.
  Future<void> close() => _closeFuture ??= _closeInternal();

  Future<void> _closeInternal() async {
    _closing = true;
    await _pending;
    _closed = true;
    _snapshot = {};
    _dataKey = null;
    await _lockFile.close();
  }
}
