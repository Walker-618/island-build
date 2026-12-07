import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:lanchat_sync_core/lanchat_sync_core.dart';

import 'app_theme.dart';
import 'desktop_shell.dart';
import 'local_settings.dart';

Future<void> showAppSettings(BuildContext context, DesktopShell? shell, {LocalSettings? settings, LocalVault? vault}) => showDialog<void>(
  context: context,
  builder: (_) => AppSettingsPanel(shell: shell, settings: settings, vault: vault),
);

class AppSettingsPanel extends StatefulWidget {
  final DesktopShell? shell;
  final LocalSettings? settings;
  final LocalVault? vault;
  final bool embedded;
  final VoidCallback? onLock;
  const AppSettingsPanel({this.shell, this.settings, this.vault, this.embedded = false, this.onLock, super.key});
  @override
  State<AppSettingsPanel> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<AppSettingsPanel> {
  bool _busy = false;
  bool _migrating = false;
  String? _error;
  Future<void> _update(Future<void> Function() action, {String? failure}) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } catch (_) {
      if (mounted) setState(() => _error = failure ?? '设置未能生效，请重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _chooseDirectory(LocalSettings settings) => _update(() async {
    final parent = await FilePicker.getDirectoryPath(dialogTitle: '选择附件保存位置');
    if (parent == null || !mounted) return;
    setState(() => _migrating = true);
    try {
      await settings.changeFilesDirectory(parent);
    } finally {
      if (mounted) setState(() => _migrating = false);
    }
  }, failure: '目录未切换。请检查空间、访问权限、目录重叠或同名文件冲突。');

  Future<void> _changePassword(LocalVault vault) async {
    final saved = await showDialog<bool>(context: context, builder: (_) => _ChangePasswordDialog(vault));
    if (saved == true && mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('解锁密码已更新。')));
  }

  @override
  Widget build(BuildContext context) {
    final shell = widget.shell;
    final settings = widget.settings;
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (shell != null) ...[
          const Text('启动与窗口', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 12),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: const Text('开机启动'),
            subtitle: const Text('登录 Windows 后自动运行 Island'),
            value: shell.startupEnabled,
            onChanged: _busy ? null : (value) => _update(() => shell.setStartup(value)),
          ),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: const Text('启动时最小化'),
            subtitle: const Text('开机启动时驻留托盘，不打开聊天窗口'),
            value: shell.preferences.startMinimized,
            onChanged: _busy ? null : (value) => _update(() => shell.update(shell.preferences.copyWith(startMinimized: value))),
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<CloseBehavior>(
            initialValue: shell.preferences.closeBehavior,
            decoration: const InputDecoration(labelText: '点击关闭按钮时'),
            items: const [
              DropdownMenuItem(value: CloseBehavior.tray, child: Text('最小化到系统托盘')),
              DropdownMenuItem(value: CloseBehavior.minimize, child: Text('最小化到任务栏')),
              DropdownMenuItem(value: CloseBehavior.exit, child: Text('退出应用')),
            ],
            onChanged: _busy
                ? null
                : (value) {
                    if (value != null) _update(() => shell.update(shell.preferences.copyWith(closeBehavior: value)));
                  },
          ),
          const SizedBox(height: 20),
          const Divider(),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: const Text('隐藏窗口时自动锁定'),
            subtitle: const Text('锁定后暂停同步。关闭此项可在托盘保持同步。'),
            value: shell.preferences.lockWhenHidden,
            onChanged: _busy ? null : (value) => _update(() => shell.update(shell.preferences.copyWith(lockWhenHidden: value))),
          ),
          if (!shell.trayReady) const Text('系统托盘当前不可用，关闭窗口时会保留在任务栏。'),
        ] else ...[
          Text(Platform.isWindows ? 'Windows 窗口服务未连接。' : '数据加密保存在此设备，后台行为由系统管理。'),
        ],
        if (settings != null) ...[
          const SizedBox(height: 14),
          DropdownButtonFormField<int>(
            initialValue: settings.unlockDelay.inMinutes,
            decoration: const InputDecoration(labelText: '离开后多久需要密码'),
            items: [
              for (final minutes in LocalSettings.unlockMinutes) DropdownMenuItem(value: minutes, child: Text(minutes == 0 ? '立即锁定' : '$minutes 分钟')),
            ],
            onChanged: _busy || shell?.preferences.lockWhenHidden == false
                ? null
                : (minutes) {
                    if (minutes != null) _update(() => settings.setUnlockDelay(minutes));
                  },
          ),
          const SizedBox(height: 8),
          const Text('应用仍在运行时适用。完全退出或手动锁定后，下次打开需要密码。', style: TextStyle(fontSize: 12, color: Colors.grey)),
        ],
        if (settings?.windowsFiles == true) ...[
          const Divider(height: 28),
          const Text('附件保存目录', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 6),
          SelectableText(settings!.filesDirectory.path),
          const SizedBox(height: 6),
          const Text('接收完成的附件会自动保存到这里的“接收文件”子目录。导出的副本可直接打开。更换目录时会复制已有文件并保留旧副本。', style: TextStyle(fontSize: 12, color: Colors.grey)),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: _busy ? null : () => _chooseDirectory(settings),
            icon: const Icon(Icons.folder_open_rounded),
            label: Text(_migrating ? '正在复制文件…' : '更换目录'),
          ),
        ],
        if (Platform.isIOS && settings != null) ...[
          const Divider(height: 28),
          const Text('接收文件自动保存', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 8),
          const Text('接收完成的图片、视频和文件会保存到“文件 → 我的 iPhone → Island → Island Files”。可从附件菜单另存到其他位置。', style: TextStyle(fontSize: 12, color: Colors.grey)),
        ],
        if (widget.vault case final vault?) ...[
          const Divider(height: 28),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.key_outlined),
            title: const Text('修改解锁密码'),
            trailing: const Icon(Icons.chevron_right),
            onTap: _busy ? null : () => _changePassword(vault),
          ),
        ],
        const SizedBox(height: 16),
        if (widget.onLock != null) ...[
          const Divider(height: 28),
          OutlinedButton.icon(onPressed: _busy ? null : widget.onLock, icon: const Icon(Icons.lock_outline_rounded), label: const Text('锁定应用')),
          const SizedBox(height: 16),
        ],
        const Text('Island 1.6.0', style: TextStyle(fontSize: 12, color: ChatColors.muted)),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ),
      ],
    );
    if (widget.embedded) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 6, 16, 16),
        child: Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: ChatColors.border),
          ),
          child: content,
        ),
      );
    }
    return AlertDialog(
      title: const Row(
        children: [
          Icon(Icons.tune_rounded),
          SizedBox(width: 12),
          Text('设置'),
          Spacer(),
          Text('1.6.0', style: TextStyle(fontSize: 13, color: ChatColors.muted)),
        ],
      ),
      content: SizedBox(width: 470, child: SingleChildScrollView(child: content)),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('完成'))],
    );
  }
}

class _ChangePasswordDialog extends StatefulWidget {
  final LocalVault vault;
  const _ChangePasswordDialog(this.vault);

  @override
  State<_ChangePasswordDialog> createState() => _ChangePasswordDialogState();
}

class _ChangePasswordDialogState extends State<_ChangePasswordDialog> {
  final _current = TextEditingController();
  final _password = TextEditingController();
  final _confirm = TextEditingController();
  bool _saving = false;
  String? _error;

  Future<void> _save() async {
    if (_saving) return;
    if (_current.text.isEmpty || _password.text.isEmpty || _password.text != _confirm.text) {
      setState(() => _error = '请填写当前密码，并确认两次新密码一致。');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.vault.changePassword(_current.text, _password.text);
      if (mounted) Navigator.pop(context, true);
    } catch (_) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = '无法修改密码，请检查当前密码和磁盘权限。';
        });
      }
    }
  }

  @override
  void dispose() {
    _current.dispose();
    _password.dispose();
    _confirm.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('修改解锁密码'),
    content: SizedBox(
      width: 320,
      child: SingleChildScrollView(
        child: Column(
          children: [
            TextField(
              controller: _current,
              obscureText: true,
              enabled: !_saving,
              decoration: const InputDecoration(labelText: '当前密码'),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _password,
              obscureText: true,
              enabled: !_saving,
              decoration: const InputDecoration(labelText: '新密码'),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _confirm,
              obscureText: true,
              enabled: !_saving,
              decoration: const InputDecoration(labelText: '确认新密码'),
            ),
            if (_error case final error?) Text(error, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(onPressed: _saving ? null : () => Navigator.pop(context), child: const Text('取消')),
      FilledButton(onPressed: _saving ? null : _save, child: Text(_saving ? '正在修改…' : '保存密码')),
    ],
  );
}
