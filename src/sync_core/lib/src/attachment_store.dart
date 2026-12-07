import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';

import 'wire_crypto.dart';

class AttachmentRef {
  static final _validId = RegExp(r'^[A-Za-z0-9_-]{32}$');
  final String id;
  final String encodedKey;
  final int size;

  const AttachmentRef._(this.id, this.encodedKey, this.size);

  static AttachmentRef? fromItem(Map<String, dynamic> item) {
    final value = item['blob'];
    if (value == null) return null;
    if (value is! Map<String, dynamic> ||
        value['format'] != 'secretstream-v1' ||
        value['id'] is! String ||
        !_validId.hasMatch(value['id'] as String) ||
        value['key'] is! String ||
        base64Decode(value['key'] as String).length != 32 ||
        item['size'] is! int ||
        (item['size'] as int) < 0 ||
        (item['size'] as int) > 9007199254740991) {
      throw const FormatException('Invalid attachment reference');
    }
    return AttachmentRef._(value['id'] as String, value['key'] as String, item['size'] as int);
  }

  Map<String, Object?> toJson() => {'format': 'secretstream-v1', 'id': id, 'key': encodedKey};
}

typedef SharedAttachment = ({String roomId, String messageId, AttachmentRef ref});

enum AttachmentTransferState { transferring, verifying, complete, failed }

class AttachmentTransfer {
  final String attachmentId;
  final String peerId;
  final bool receiving;
  final int bytes;
  final AttachmentTransferState state;
  const AttachmentTransfer(this.attachmentId, this.peerId, this.receiving, this.bytes, this.state);
}

/// Attachment ciphertext is stored independently of the encrypted chat snapshot.
/// A fresh per-file key and a finalized, authenticated stream protect each blob.
class AttachmentStore {
  static const chunkBytes = 256 * 1024;
  final Directory directory;
  final Set<String> _available = {};
  late final Future<Sodium> _sodium = Future.sync(SodiumInit.init);

  AttachmentStore(this.directory);

  Future<void> load() async {
    if (!await directory.exists()) return;
    await for (final entry in directory.list(followLinks: false)) {
      if (entry is! File) continue;
      final name = entry.uri.pathSegments.last;
      if (name.endsWith('.blob')) {
        final id = name.substring(0, name.length - 5);
        if (AttachmentRef._validId.hasMatch(id)) _available.add(id);
      }
    }
  }

  bool has(AttachmentRef ref) => _available.contains(ref.id);
  File ciphertext(AttachmentRef ref) => File('${directory.path}/${ref.id}.blob');

  Future<AttachmentRef> stageFile(File file) async => _stage(file.openRead(), await file.length());
  Future<AttachmentRef> stageBytes(Uint8List bytes) => _stage(Stream.value(bytes), bytes.length);

  Future<AttachmentRef> _stage(Stream<List<int>> input, int size) async {
    final sodium = await _sodium;
    final key = sodium.crypto.secretStream.keygen();
    final ref = AttachmentRef._(randomToken(), base64Encode(key.extractBytes()), size);
    try {
      final sealed = sodium.crypto.secretStream.pushChunked(messageStream: _checkSize(input, size), key: key, chunkSize: chunkBytes);
      await _commit(ref, (file) async {
        final sink = file.openWrite();
        try {
          await sink.addStream(sealed);
          await sink.flush();
        } finally {
          await sink.close();
        }
      });
      return ref;
    } finally {
      key.dispose();
    }
  }

  Stream<List<int>> _checkSize(Stream<List<int>> input, int size, {void Function(int)? onBytes}) async* {
    var bytes = 0;
    await for (final chunk in input) {
      bytes += chunk.length;
      if (bytes > size) throw const FormatException('Attachment exceeds its signed size');
      onBytes?.call(bytes);
      yield chunk;
    }
    if (bytes != size) throw const FormatException('Incomplete attachment');
  }

  Future<void> receive(AttachmentRef ref, Stream<List<int>> input, {required void Function(int) onBytes}) async {
    if (has(ref)) return;
    final sodium = await _sodium;
    final key = SecureKey.fromList(sodium, base64Decode(ref.encodedKey));
    try {
      await _commit(ref, (file) async {
        final output = await file.open(mode: FileMode.write);
        // Backpressure comes from disk writes. The ciphertext is saved as it
        // arrives, while the same stream is authenticated and counted.
        Stream<List<int>> tee() async* {
          var received = 0;
          final limit = ref.size + sodium.crypto.secretStream.headerBytes + (ref.size ~/ chunkBytes + 2) * sodium.crypto.secretStream.aBytes;
          await for (final chunk in input) {
            received += chunk.length;
            if (received > limit) throw const FormatException('Attachment stream exceeds its signed size');
            await output.writeFrom(chunk);
            yield chunk;
          }
        }

        try {
          final opened = sodium.crypto.secretStream.pullChunked(cipherStream: tee(), key: key, chunkSize: chunkBytes);
          await _checkSize(opened, ref.size, onBytes: onBytes).drain<void>();
          await output.flush();
        } finally {
          await output.close();
        }
      });
    } finally {
      key.dispose();
    }
  }

  Stream<List<int>> open(AttachmentRef ref) async* {
    final sodium = await _sodium;
    final key = SecureKey.fromList(sodium, base64Decode(ref.encodedKey));
    try {
      yield* _checkSize(sodium.crypto.secretStream.pullChunked(cipherStream: ciphertext(ref).openRead(), key: key, chunkSize: chunkBytes), ref.size);
    } finally {
      key.dispose();
    }
  }

  Future<Uint8List?> preview(AttachmentRef ref) async {
    // The preview limit is independent of what can be transferred or exported.
    if (!has(ref) || ref.size > 32 * 1024 * 1024) return null;
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in open(ref)) {
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  }

  Future<void> _commit(AttachmentRef ref, Future<void> Function(File) write) async {
    await directory.create(recursive: true);
    final target = ciphertext(ref);
    final temporary = File('${target.path}.${randomToken(8)}.part');
    try {
      await write(temporary);
      await temporary.rename(target.path);
      _available.add(ref.id);
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }
  }

  Future<void> discard(AttachmentRef ref) async {
    final file = ciphertext(ref);
    if (await file.exists()) await file.delete();
    _available.remove(ref.id);
  }
}
