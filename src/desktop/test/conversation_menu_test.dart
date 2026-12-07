import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lanchat/app_theme.dart';
import 'package:lanchat/chat_workspace.dart';
import 'package:lanchat_sync_core/lanchat_sync_core.dart';

void main() {
  testWidgets('phone long press can cancel and then delete all three conversations persistently', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    late Directory directory;
    late LocalVault vault;
    await tester.runAsync(() async {
      directory = await Directory.systemTemp.createTemp('island-room-menu-test-');
      vault = await LocalVault.create(File('${directory.path}/history.vault'), 'test-password', {
        'rooms': [
          for (var i = 0; i < 3; i++)
            {
              'id': 'room-$i',
              'name': '对话 $i',
              'messages': [
                {'id': 'message-$i', 'kind': 'text', 'text': 'fixture $i', 'time': '2026-12-07T12:00:00Z'},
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

    Future<void> open() => tester.pumpWidget(
      MaterialApp(
        theme: chatTheme(),
        home: ChatWorkspace(vault: vault, onLock: () async {}),
      ),
    );
    await open();
    Future<void> press(Finder tile) async {
      await tester.runAsync(() async {
        final gesture = await tester.startGesture(tester.getCenter(tile));
        await Future<void>.delayed(const Duration(milliseconds: 650));
        await gesture.up();
      });
    }

    await press(find.byKey(const ValueKey('room-room-0')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('删除会话'), findsOneWidget);
    await tester.runAsync(() => tester.tap(find.text('删除会话')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(vault.snapshot['rooms'], hasLength(3));

    for (var i = 0; i < 3; i++) {
      final tile = find.byKey(ValueKey('room-room-$i'));
      await press(tile);
      await tester.pumpAndSettle();
      expect(find.text('置顶'), findsOneWidget);
      expect(find.text('修改标题'), findsOneWidget);
      await tester.runAsync(() => tester.tap(find.text('删除会话')));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.widgetWithText(FilledButton, '删除会话'));
        for (var retry = 0; retry < 100 && (vault.snapshot['rooms'] as List).length != 2 - i; retry++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
      await tester.pumpAndSettle();
      expect(tile, findsNothing);
      expect(vault.snapshot['rooms'], hasLength(2 - i));
      expect(vault.snapshot['deletedRooms'], hasLength(i + 1));
      expect(tester.takeException(), isNull);
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      await vault.close();
      vault = await LocalVault.open(File('${directory.path}/history.vault'), 'test-password');
    });
    await open();
    expect(vault.snapshot['rooms'], isEmpty);
    expect(vault.snapshot['deletedRooms'], hasLength(3));
    expect(find.byKey(const ValueKey('room-room-0')), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
