import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:launch_at_startup/launch_at_startup.dart';
import 'package:path_provider/path_provider.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

enum CloseBehavior { tray, minimize, exit }

class DesktopPreferences {
  final CloseBehavior closeBehavior;
  final bool startMinimized;
  final bool lockWhenHidden;
  const DesktopPreferences({this.closeBehavior = CloseBehavior.tray, this.startMinimized = false, this.lockWhenHidden = true});
  factory DesktopPreferences.fromJson(Map<String, dynamic> json) => DesktopPreferences(
    closeBehavior: CloseBehavior.values.where((v) => v.name == json['closeBehavior']).firstOrNull ?? CloseBehavior.tray,
    startMinimized: json['startMinimized'] == true,
    lockWhenHidden: json['lockWhenHidden'] != false,
  );
  Map<String, Object> toJson() => {'closeBehavior': closeBehavior.name, 'startMinimized': startMinimized, 'lockWhenHidden': lockWhenHidden};
  DesktopPreferences copyWith({CloseBehavior? closeBehavior, bool? startMinimized, bool? lockWhenHidden}) => DesktopPreferences(
    closeBehavior: closeBehavior ?? this.closeBehavior,
    startMinimized: startMinimized ?? this.startMinimized,
    lockWhenHidden: lockWhenHidden ?? this.lockWhenHidden,
  );
}

/// Owns only window/preferences integration, never message content or passwords.
class DesktopShell extends ChangeNotifier with WindowListener, TrayListener {
  DesktopPreferences preferences = const DesktopPreferences();
  bool startupEnabled = false;
  bool trayReady = false;
  bool _exiting = false;
  Future<void> Function()? onLock;
  ValueChanged<bool>? onVisibilityChanged;
  late File _preferencesFile;

  static Future<DesktopShell?> initialize(List<String> args) async {
    if (!Platform.isWindows) return null;
    final shell = DesktopShell();
    final support = await getApplicationSupportDirectory();
    shell._preferencesFile = File('${support.path}/LanChat/preferences.json');
    if (await shell._preferencesFile.exists()) {
      try {
        shell.preferences = DesktopPreferences.fromJson(jsonDecode(await shell._preferencesFile.readAsString()) as Map<String, dynamic>);
      } catch (_) {
        /* Invalid preferences cannot hide the window permanently. */
      }
    }
    launchAtStartup.setup(appName: 'LanChat', appPath: Platform.resolvedExecutable, args: ['--startup']);
    try {
      shell.startupEnabled = await launchAtStartup.isEnabled();
    } catch (_) {
      shell.startupEnabled = false;
    }
    await windowManager.ensureInitialized();
    windowManager.addListener(shell);
    await windowManager.setPreventClose(true);
    trayManager.addListener(shell);
    try {
      await trayManager.setIcon('assets/tray.ico');
      await trayManager.setToolTip('Island');
      await trayManager.setContextMenu(
        Menu(
          items: [
            MenuItem(key: 'open', label: '打开 Island'),
            MenuItem(key: 'lock', label: '锁定'),
            MenuItem.separator(),
            MenuItem(key: 'exit', label: '退出'),
          ],
        ),
      );
      shell.trayReady = true;
    } catch (_) {
      shell.trayReady = false;
    }
    final startHidden = (args.contains('--startup') && shell.preferences.startMinimized) || args.contains('--minimized');
    await windowManager.waitUntilReadyToShow(
      const WindowOptions(size: Size(1200, 800), minimumSize: Size(700, 540), center: true, title: 'Island'),
      () async {
        if (startHidden && shell.trayReady) {
          await windowManager.hide();
        } else {
          await windowManager.show();
          if (startHidden) await windowManager.minimize();
        }
      },
    );
    return shell;
  }

  Future<void> update(DesktopPreferences next) async {
    await _preferencesFile.parent.create(recursive: true);
    final temporary = File('${_preferencesFile.path}.next');
    await temporary.writeAsString(jsonEncode(next.toJson()), flush: true);
    await temporary.rename(_preferencesFile.path);
    preferences = next;
    notifyListeners();
  }

  Future<void> setStartup(bool enabled) async {
    final success = enabled ? await launchAtStartup.enable() : await launchAtStartup.disable();
    if (!success) throw StateError('Windows rejected startup setting');
    startupEnabled = await launchAtStartup.isEnabled();
    notifyListeners();
  }

  Future<void> show() async {
    await windowManager.show();
    await windowManager.restore();
    await windowManager.focus();
    onVisibilityChanged?.call(true);
  }

  Future<void> exit() async {
    if (_exiting) return;
    _exiting = true;
    try {
      await onLock?.call();
      if (trayReady) await trayManager.destroy();
      await windowManager.setPreventClose(false);
      await windowManager.destroy();
    } catch (_) {
      _exiting = false;
      await show();
      rethrow;
    }
  }

  @override
  void onWindowClose() {
    unawaited(_handleClose());
  }

  @override
  void onWindowMinimize() => onVisibilityChanged?.call(false);

  @override
  void onWindowRestore() => onVisibilityChanged?.call(true);

  Future<void> _handleClose() async {
    if (preferences.closeBehavior == CloseBehavior.exit) {
      await exit();
    } else if (preferences.closeBehavior == CloseBehavior.tray && trayReady) {
      await windowManager.hide();
      onVisibilityChanged?.call(false);
    } else {
      await windowManager.minimize();
    }
  }

  @override
  void onTrayIconMouseDown() {
    unawaited(show());
  }

  @override
  void onTrayIconRightMouseDown() {
    unawaited(trayManager.popUpContextMenu());
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case 'open':
        unawaited(show());
      case 'lock':
        unawaited(onLock?.call() ?? Future.value());
      case 'exit':
        unawaited(exit());
    }
  }
}
