import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lanchat/app_theme.dart';
import 'package:lanchat/chat_workspace.dart';
import 'package:lanchat_sync_core/lanchat_sync_core.dart';

void main() {
  for (final phone in [false, true]) {
    testWidgets('${phone ? 'phone long press' : 'desktop right click'} can delete file, video and bundled messages', (tester) async {
      tester.view.physicalSize = phone ? const Size(390, 844) : const Size(1200, 850);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      late Directory directory;
      late LocalVault vault;
      Map<String, dynamic> file(String name) => {'name': name, 'size': 3, 'bytes': 'AQID', 'isImage': false};
      await tester.runAsync(() async {
        directory = await Directory.systemTemp.createTemp('island-attachment-menu-test-');
        vault = await LocalVault.create(File('${directory.path}/history.vault'), 'test-password', {
          'rooms': [
            {
              'id': 'room',
              'name': '测试会话',
              'messages': [
                {'id': 'file', 'kind': 'file', 'time': '2026-12-07T12:00:00Z', ...file('document.txt')},
                {'id': 'video', 'kind': 'file', 'time': '2026-12-07T12:00:01Z', ...file('movie.mov')},
                {
                  'id': 'bundle',
                  'kind': 'bundle',
                  'time': '2026-12-07T12:00:02Z',
                  'text': '一条包含多个文件的消息',
                  'items': [file('first.pdf'), file('second.zip')],
                },
              ],
            },
          ],
        });
      });
      addTearDown(
        () => tester.runAsync(() async {
          await vault.close();
          await directory.delete(recursive: true);
        }),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: chatTheme(),
          home: ChatWorkspace(vault: vault, onLock: () async {}),
        ),
      );
      if (phone) {
        await tester.tap(find.byKey(const ValueKey('room-room')));
        await tester.pumpAndSettle();
      }
      final fixtures = [('file', 'document.txt'), ('video', 'movie.mov'), ('bundle', 'first.pdf')];
      Future<void> menu(Finder tile) async {
        await tester.runAsync(() async {
          if (phone) {
            final gesture = await tester.startGesture(tester.getCenter(tile));
            await Future<void>.delayed(const Duration(milliseconds: 650));
            await gesture.up();
          } else {
            await tester.tap(tile, buttons: kSecondaryMouseButton);
          }
        });
      }

      for (var i = 0; i < fixtures.length; i++) {
        final (id, name) = fixtures[i];
        final tile = find.byKey(ValueKey('attachment-$id-$name'));
        await tester.ensureVisible(tile);
        await menu(tile);
        await tester.pumpAndSettle();
        expect(find.text('另存为'), findsOneWidget);
        expect(find.text('收藏').last, findsOneWidget);
        expect(find.text('删除'), findsOneWidget);
        if (id == 'video') expect(find.text('播放视频'), findsOneWidget);
        await tester.runAsync(() => tester.tap(find.text('删除')));
        await tester.pumpAndSettle();
        if (i == 0) {
          await tester.tap(find.text('取消'));
          await tester.pumpAndSettle();
          expect(tile, findsOneWidget);
          await menu(tile);
          await tester.pumpAndSettle();
          await tester.runAsync(() => tester.tap(find.text('删除')));
          await tester.pumpAndSettle();
        }
        await tester.runAsync(() async {
          await tester.tap(find.widgetWithText(FilledButton, '删除'));
          for (var retry = 0; retry < 100 && (((vault.snapshot['rooms'] as List).single as Map)['messages'] as List).length != 2 - i; retry++) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        });
        await tester.pumpAndSettle();
        expect(tile, findsNothing);
        expect(vault.snapshot['deletions'], hasLength(i + 1));
        expect(tester.takeException(), isNull);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        await vault.close();
        vault = await LocalVault.open(File('${directory.path}/history.vault'), 'test-password');
      });
      expect(((vault.snapshot['rooms'] as List).single as Map)['messages'], isEmpty);
      expect(vault.snapshot['deletions'], hasLength(3));
    });
  }
}
