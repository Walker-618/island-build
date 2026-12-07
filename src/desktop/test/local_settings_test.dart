import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lanchat/local_settings.dart';
import 'package:path/path.dart' as path;

void main() {
  test('automatic saves survive restart, retry incomplete writes and migrate with the folder', () async {
    final root = await Directory.systemTemp.createTemp('island-autosave-');
    addTearDown(() => root.delete(recursive: true));
    final settings = LocalSettings(Directory(path.join(root.path, 'support')), windowsFiles: true);
    final first = await settings.autoSaveAttachment('blob-a', 'photo.png', Stream.value([1, 2, 3]));
    final reloaded = await LocalSettings.load(settings.support, windowsFiles: true);
    final same = await reloaded.autoSaveAttachment('blob-a', 'photo.png', Stream.value([9]));
    expect(same, first);
    expect(await File(same).readAsBytes(), [1, 2, 3]);
    await expectLater(
      reloaded.autoSaveAttachment('blob-b', 'video.mp4', Stream.error(const FileSystemException('interrupted'))),
      throwsA(isA<FileSystemException>()),
    );
    final retry = await reloaded.autoSaveAttachment('blob-b', 'video.mp4', Stream.value([4, 5]));
    expect(await File(retry).readAsBytes(), [4, 5]);
    final parent = await Directory(path.join(root.path, 'new')).create();
    await reloaded.changeFilesDirectory(parent.path);
    final moved = await reloaded.autoSaveAttachment('blob-a', 'photo.png', Stream.value([9]));
    expect(await File(moved).readAsBytes(), [1, 2, 3]);
  });

  test('changing the attachment folder copies files and keeps the setting on conflict', () async {
    final root = await Directory.systemTemp.createTemp('lanchat-files-');
    addTearDown(() => root.delete(recursive: true));
    final support = Directory(path.join(root.path, 'support'));
    final settings = LocalSettings(support, windowsFiles: true);
    await settings.setUnlockDelay(5);

    final source = settings.filesDirectory;
    final first = await settings.saveAttachment('report.txt', [1, 2, 3]);
    final second = await settings.saveAttachment('report.txt', [4, 5, 6]);
    expect(path.basename(second), 'report (1).txt');
    final nested = await Directory(path.join(source.path, 'nested')).create();
    await File(path.join(nested.path, 'note')).writeAsString('nested data');

    final destination = await Directory(path.join(root.path, 'new')).create();
    await settings.changeFilesDirectory(destination.path);
    expect(await File(first).readAsBytes(), [1, 2, 3]);
    expect(await File(path.join(settings.filesDirectory.path, 'report.txt')).readAsBytes(), [1, 2, 3]);
    expect(await File(path.join(settings.filesDirectory.path, 'nested', 'note')).readAsString(), 'nested data');
    expect(await settings.saveAttachment('photo.png', [7]), startsWith(settings.filesDirectory.path));
    final reloaded = await LocalSettings.load(support, windowsFiles: true);
    expect(reloaded.filesDirectory.path, settings.filesDirectory.path);
    expect(reloaded.unlockDelay, const Duration(minutes: 5));

    final conflictParent = await Directory(path.join(root.path, 'conflict')).create();
    final conflict = await Directory(path.join(conflictParent.path, 'LanChat 文件')).create();
    final existing = await File(path.join(conflict.path, 'report.txt')).writeAsString('existing file');
    await expectLater(reloaded.changeFilesDirectory(conflictParent.path), throwsA(isA<FileSystemException>()));
    expect(reloaded.filesDirectory.path, settings.filesDirectory.path);
    expect(await existing.readAsString(), 'existing file');
  });
}
