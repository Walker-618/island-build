import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lanchat/desktop_shell.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('window_manager');
  const tray = MethodChannel('tray_manager');
  final calls = <String>[];
  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return null;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(tray, (call) async {
      calls.add('tray:${call.method}');
      return null;
    });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(tray, null);
  });
  test('preferences default to tray and survive serialization', () {
    const defaults = DesktopPreferences();
    expect(defaults.closeBehavior, CloseBehavior.tray);
    final next = defaults.copyWith(startMinimized: true, closeBehavior: CloseBehavior.minimize);
    final restored = DesktopPreferences.fromJson(next.toJson());
    expect(restored.startMinimized, isTrue);
    expect(restored.closeBehavior, CloseBehavior.minimize);
    expect(DesktopPreferences.fromJson({'closeBehavior': 'invalid'}).closeBehavior, CloseBehavior.tray);
  });
  test('closing with tray ready hides instead of destroying; unavailable tray falls back to taskbar', () async {
    final shell = DesktopShell()..trayReady = true;
    shell.onWindowClose();
    await Future<void>.delayed(Duration.zero);
    expect(calls, ['hide']);
    shell.trayReady = false;
    shell.onWindowClose();
    await Future<void>.delayed(Duration.zero);
    expect(calls, ['hide', 'minimize']);
    shell.dispose();
  });
  test('real exit waits for pending record flush before window destruction', () async {
    final pending = Completer<void>();
    final shell = DesktopShell()..onLock = () => pending.future;
    final exiting = shell.exit();
    await Future<void>.delayed(Duration.zero);
    expect(calls, isNot(contains('destroy')));
    pending.complete();
    await exiting;
    expect(calls, ['setPreventClose', 'destroy']);
    shell.dispose();
  });
}
