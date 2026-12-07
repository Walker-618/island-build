import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:lanchat_sync_core/lanchat_sync_core.dart';
import 'package:path_provider/path_provider.dart';

import 'app_theme.dart';
import 'chat_workspace.dart';
import 'desktop_shell.dart';
import 'local_settings.dart';
import 'settings_dialog.dart';
import 'privacy_navigation.dart';

export 'chat_workspace.dart';
export 'privacy_navigation.dart';

final _privacyNavigation = PrivacyNavigatorObserver();

String _newDeviceName() {
  const adjectives = ['晴空', '海风', '微光', '晨露', '月白', '云边', '初夏', '薄雾', '轻舟', '星野', '青岚', '暖阳'];
  const fruits = ['蜜桃', '青柚', '葡萄', '芒果', '梨子', '橘子', '荔枝', '樱桃', '桑葚', '蓝莓', '石榴', '枇杷', '柠檬', '甜瓜', '杨梅', '青梅'];
  final random = Random.secure();
  return '${adjectives[random.nextInt(adjectives.length)]}${fruits[random.nextInt(fruits.length)]} ${random.nextInt(100).toString().padLeft(2, '0')}';
}

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  final shell = await DesktopShell.initialize(args);
  runApp(LanChatApp(shell: shell));
}

class LanChatApp extends StatelessWidget {
  final DesktopShell? shell;
  const LanChatApp({this.shell, super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Island',
    debugShowCheckedModeBanner: false,
    navigatorObservers: [_privacyNavigation],
    locale: const Locale('zh', 'CN'),
    supportedLocales: const [Locale('zh', 'CN')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    theme: chatTheme(),
    builder: (context, child) => Platform.isIOS ? _PrivacyCurtain(child: child!) : child!,
    home: VaultGate(shell: shell),
  );
}

class _PrivacyCurtain extends StatefulWidget {
  final Widget child;
  const _PrivacyCurtain({required this.child});

  @override
  State<_PrivacyCurtain> createState() => _PrivacyCurtainState();
}

class _PrivacyCurtainState extends State<_PrivacyCurtain> with WidgetsBindingObserver {
  bool _covered = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    setState(() => _covered = state != AppLifecycleState.resumed);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      widget.child,
      if (_covered)
        const ColoredBox(
          color: ChatColors.canvas,
          child: Center(child: BrandMark(size: 54)),
        ),
    ],
  );
}

class VaultGate extends StatefulWidget {
  final DesktopShell? shell;
  const VaultGate({this.shell, super.key});
  @override
  State<VaultGate> createState() => _VaultGateState();
}

class _VaultGateState extends State<VaultGate> {
  final _password = TextEditingController();
  final _confirmation = TextEditingController();
  File? _file;
  bool _existing = false;
  bool _busy = false;
  String? _error;
  LocalVault? _vault;
  DeviceSession? _session;
  LocalSettings? _settings;

  @override
  void initState() {
    super.initState();
    widget.shell?.onLock = _lock;
    unawaited(_locate());
  }

  Future<void> _locate() async {
    try {
      final root = await getApplicationSupportDirectory();
      final file = File('${root.path}/LanChat/history.vault');
      final documents = Platform.isIOS ? await getApplicationDocumentsDirectory() : null;
      final settings = await LocalSettings.load(
        file.parent,
        windowsFiles: Platform.isWindows,
        defaultFilesDirectory: documents == null ? null : Directory('${documents.path}/Island Files'),
      );
      final exists = await file.exists();
      if (mounted) {
        setState(() {
          _file = file;
          _existing = exists;
          _settings = settings;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _error = '无法打开数据目录，请检查本机权限。');
    }
  }

  Future<void> _unlock() async {
    if (_busy || _file == null) return;
    if (!_existing && (_password.text.isEmpty || _password.text != _confirmation.text)) {
      setState(() => _error = '请输入密码，并确认两次输入一致。');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final vault = _existing
          ? await LocalVault.open(_file!, _password.text)
          : await LocalVault.create(_file!, _password.text, {
              'rooms': [
                {'id': 'personal', 'name': '私人空间', 'messages': <Object?>[]},
                {'id': 'work', 'name': '工作资料', 'messages': <Object?>[]},
                {'id': 'common', 'name': '文件传输助手', 'messages': <Object?>[]},
              ],
              'nextSequence': 1,
            });
      _password.clear();
      _confirmation.clear();
      DeviceSession session;
      try {
        final previousName = ((vault.snapshot['network'] as Map?)?['identity'] as Map?)?['name'] as String?;
        final legacyName =
            (Platform.isWindows || Platform.isIOS) && previousName != null && !RegExp(r'^[\u4e00-\u9fff]{4} [0-9]{2}$').hasMatch(previousName);
        session = await DeviceSession.open(vault, _newDeviceName(), replaceName: legacyName);
      } catch (_) {
        await vault.close();
        rethrow;
      }
      if (mounted) {
        setState(() {
          _vault = vault;
          _session = session;
          _existing = true;
        });
      } else {
        await session.close();
        await vault.close();
      }
    } catch (_) {
      if (mounted) setState(() => _error = _existing ? '无法解锁，请检查密码。数据也可能正被另一个窗口使用。' : '创建失败，请检查磁盘权限与可用空间。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _lock() async {
    final vault = _vault;
    if (vault == null) return;
    await _session?.close();
    await vault.close();
    if (mounted) {
      setState(() {
        _vault = null;
        _session = null;
      });
    }
  }

  @override
  void dispose() {
    widget.shell?.onLock = null;
    _password.dispose();
    _confirmation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_vault != null) {
      return ChatWorkspace(
        vault: _vault!,
        onLock: _lock,
        shell: widget.shell,
        session: _session,
        settings: _settings,
        dismissOverlays: _privacyNavigation.dismissOverlays,
      );
    }
    return Scaffold(
      backgroundColor: ChatColors.canvas,
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 6, 12, 2),
              child: Row(
                children: [
                  const BrandMark(size: 30),
                  const SizedBox(width: 10),
                  Expanded(child: Text('Island', style: Theme.of(context).textTheme.titleMedium)),
                  IconButton(
                    tooltip: '设置',
                    onPressed: () => showAppSettings(context, widget.shell, settings: _settings),
                    icon: const Icon(Icons.tune_rounded),
                  ),
                ],
              ),
            ),
            Expanded(
              child: Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 12),
                  child: Container(
                    width: 410,
                    padding: const EdgeInsets.symmetric(horizontal: 26, vertical: 28),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: ChatColors.border),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const Center(child: BrandMark(size: 58)),
                        const SizedBox(height: 24),
                        Text(
                          _existing ? '欢迎回来' : '建立你的私人空间',
                          textAlign: TextAlign.center,
                          style: const TextStyle(fontSize: 25, fontWeight: FontWeight.w600, color: ChatColors.ink),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          _existing ? '解锁后，继续你的消息与文件' : '让消息和文件，在设备间自然流动',
                          textAlign: TextAlign.center,
                          style: const TextStyle(color: ChatColors.muted, fontSize: 13),
                        ),
                        const SizedBox(height: 30),
                        TextField(
                          controller: _password,
                          obscureText: true,
                          enabled: !_busy,
                          decoration: const InputDecoration(labelText: '解锁密码'),
                          onSubmitted: (_) => unawaited(_unlock()),
                        ),
                        if (!_existing) ...[
                          const SizedBox(height: 12),
                          TextField(
                            controller: _confirmation,
                            obscureText: true,
                            enabled: !_busy,
                            decoration: const InputDecoration(labelText: '确认密码'),
                            onSubmitted: (_) => unawaited(_unlock()),
                          ),
                          const SizedBox(height: 12),
                          const Text('密码用于解锁本机数据，请妥善保管。', style: TextStyle(fontSize: 12, color: ChatColors.muted)),
                        ],
                        if (_error != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 16),
                            child: Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error, fontSize: 12)),
                          ),
                        const SizedBox(height: 24),
                        FilledButton(
                          onPressed: _file == null || _busy ? null : _unlock,
                          child: Text(
                            _busy
                                ? '正在解锁…'
                                : _existing
                                ? '解锁'
                                : '开始使用',
                          ),
                        ),
                        const SizedBox(height: 26),
                        const Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(Icons.lock_outline_rounded, size: 13, color: ChatColors.muted),
                            SizedBox(width: 5),
                            Text('端侧加密 · V1', style: TextStyle(fontSize: 11, color: ChatColors.muted)),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
