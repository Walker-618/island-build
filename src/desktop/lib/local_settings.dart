import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;

class LocalSettings {
  static const unlockMinutes = [0, 1, 5, 15, 30, 60];
  final Directory support;
  final bool windowsFiles;
  final Directory? defaultFilesDirectory;
  int _unlockDelay = 0;
  String? _filesPath;
  Future<void> _pending = Future.value();

  LocalSettings(this.support, {required this.windowsFiles, this.defaultFilesDirectory});

  File get _file => File(path.join(support.path, 'local-settings.json'));
  Duration get unlockDelay => Duration(minutes: _unlockDelay);
  Directory get filesDirectory => Directory(_filesPath ?? defaultFilesDirectory?.path ?? path.join(support.path, 'Files'));

  static Future<LocalSettings> load(Directory support, {required bool windowsFiles, Directory? defaultFilesDirectory}) async {
    final settings = LocalSettings(support, windowsFiles: windowsFiles, defaultFilesDirectory: defaultFilesDirectory);
    try {
      if (await settings._file.exists()) {
        final json = jsonDecode(await settings._file.readAsString()) as Map<String, dynamic>;
        final minutes = json['unlockDelay'];
        if (unlockMinutes.contains(minutes)) settings._unlockDelay = minutes as int;
        final files = json['filesDirectory'];
        if (files is String && path.isAbsolute(files)) settings._filesPath = files;
      }
    } catch (_) {
      // The default delay and directory are usable if preferences are damaged.
    }
    return settings;
  }

  Future<T> _serialize<T>(Future<T> Function() action) {
    final operation = _pending.then((_) => action());
    _pending = operation.then<void>((_) {}, onError: (Object error, StackTrace trace) {});
    return operation;
  }

  Future<void> _write(int delay, String? directory) async {
    await support.create(recursive: true);
    final temporary = File('${_file.path}.next');
    await temporary.writeAsString(jsonEncode({'unlockDelay': delay, 'filesDirectory': directory}), flush: true);
    await temporary.rename(_file.path);
    _unlockDelay = delay;
    _filesPath = directory;
  }

  Future<void> setUnlockDelay(int minutes) {
    if (!unlockMinutes.contains(minutes)) throw ArgumentError.value(minutes);
    return _serialize(() => _write(minutes, _filesPath));
  }

  Future<void> changeFilesDirectory(String parent) => _serialize(() async {
    final selected = Directory(await Directory(parent).resolveSymbolicLinks());
    final source = filesDirectory;
    final target = Directory(path.join(selected.path, 'LanChat 文件'));
    final sourceExists = await source.exists();
    if (sourceExists) await _ensureFolder(source);
    final oldPath = sourceExists ? await source.resolveSymbolicLinks() : path.absolute(source.path);
    final newPath = path.normalize(target.path);
    if (path.equals(oldPath, newPath)) return;
    if (path.isWithin(oldPath, newPath) || path.isWithin(newPath, oldPath)) {
      throw const FileSystemException('The directories overlap');
    }
    await _ensureFolder(target);
    if (sourceExists) await _copyFolder(Directory(oldPath), target);
    await _write(_unlockDelay, newPath);
  });

  Future<void> _ensureFolder(Directory directory) async {
    final type = await FileSystemEntity.type(directory.path, followLinks: false);
    if (type != FileSystemEntityType.directory && type != FileSystemEntityType.notFound) {
      throw const FileSystemException('Storage folder is not a regular directory');
    }
    if (type == FileSystemEntityType.notFound) await directory.create(recursive: true);
    final resolved = await directory.resolveSymbolicLinks();
    final parent = await directory.parent.resolveSymbolicLinks();
    if (!path.equals(resolved, path.join(parent, path.basename(directory.path)))) {
      throw const FileSystemException('Linked storage folders are not supported');
    }
  }

  Future<void> _copyFolder(Directory source, Directory target) async {
    await for (final entry in source.list(followLinks: false)) {
      final name = path.basename(entry.path);
      final destination = path.join(target.path, name);
      if (entry is Directory) {
        if (!path.equals(await entry.resolveSymbolicLinks(), entry.path)) throw const FileSystemException('Linked source folder');
        final folder = Directory(destination);
        await _ensureFolder(folder);
        await _copyFolder(entry, folder);
      } else if (entry is File) {
        final output = File(destination);
        final existing = await FileSystemEntity.type(output.path, followLinks: false);
        final digest = await sha256.bind(entry.openRead()).first;
        if (existing == FileSystemEntityType.notFound) {
          await output.create(exclusive: true);
          try {
            final sink = output.openWrite();
            try {
              await sink.addStream(entry.openRead());
              await sink.flush();
            } finally {
              await sink.close();
            }
            if (digest != await sha256.bind(output.openRead()).first) throw const FileSystemException('Copied file did not match');
          } catch (_) {
            await output.delete();
            rethrow;
          }
        } else if (existing != FileSystemEntityType.file || digest != await sha256.bind(output.openRead()).first) {
          throw const FileSystemException('Destination contains a different file with the same name');
        }
      } else {
        throw const FileSystemException('Linked files are not copied');
      }
    }
  }

  Future<String> saveAttachment(String name, List<int> bytes) => saveAttachmentStream(name, Stream.value(bytes));

  Future<String> autoSaveAttachment(String id, String name, Stream<List<int>> bytes) => _serialize(() async {
    final folder = Directory(path.join(filesDirectory.path, '接收文件', sha256.convert(utf8.encode(id)).toString()));
    await _ensureFolder(filesDirectory);
    await _ensureFolder(folder.parent);
    await _ensureFolder(folder);
    var safe = path.windows.basename(name).replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_').replaceFirst(RegExp(r'[. ]+$'), '');
    if (safe.isEmpty || RegExp(r'^(CON|PRN|AUX|NUL|COM[0-9¹²³]|LPT[0-9¹²³])(\.|$)', caseSensitive: false).hasMatch(safe)) safe = '附件_$safe';
    final file = File(path.join(folder.path, safe));
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.file) return file.path;
    if (type != FileSystemEntityType.notFound) throw const FileSystemException('Invalid attachment destination');
    final temporary = File('${file.path}.part');
    if (await FileSystemEntity.type(temporary.path, followLinks: false) != FileSystemEntityType.notFound) {
      if (await FileSystemEntity.type(temporary.path, followLinks: false) != FileSystemEntityType.file) {
        throw const FileSystemException('Invalid partial destination');
      }
      await temporary.delete();
    }
    try {
      final sink = temporary.openWrite();
      try {
        await sink.addStream(bytes);
        await sink.flush();
      } finally {
        await sink.close();
      }
      await temporary.rename(file.path);
      return file.path;
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }
  });

  Future<String> saveAttachmentStream(String name, Stream<List<int>> bytes) => _serialize(() async {
    final folder = filesDirectory;
    await _ensureFolder(folder);
    final basename = path.windows.basename(name);
    var safe = basename.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_').replaceFirst(RegExp(r'[. ]+$'), '');
    if (safe.isEmpty || RegExp(r'^(CON|PRN|AUX|NUL|COM[0-9¹²³]|LPT[0-9¹²³])(\.|$)', caseSensitive: false).hasMatch(safe)) {
      safe = '附件_$safe';
    }
    final extension = path.extension(safe);
    final stem = path.basenameWithoutExtension(safe);
    for (var index = 0; index < 1000; index++) {
      final filename = index == 0 ? safe : '$stem ($index)$extension';
      final file = File(path.join(folder.path, filename));
      if (await FileSystemEntity.type(file.path, followLinks: false) != FileSystemEntityType.notFound) continue;
      await file.create(exclusive: true);
      try {
        final sink = file.openWrite();
        try {
          await sink.addStream(bytes);
          await sink.flush();
        } finally {
          await sink.close();
        }
        return file.path;
      } catch (_) {
        await file.delete();
        rethrow;
      }
    }
    throw const FileSystemException('No available attachment filename');
  });
}
