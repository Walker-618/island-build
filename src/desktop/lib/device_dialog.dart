import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:lanchat_sync_core/lanchat_sync_core.dart';

import 'app_theme.dart';
import 'lan_discovery.dart';

class DeviceDialog extends StatefulWidget {
  final DeviceSession session;
  final LanDiscovery? discovery;
  final bool embedded;
  const DeviceDialog({required this.session, this.discovery, this.embedded = false, super.key});
  @override
  State<DeviceDialog> createState() => _DeviceDialogState();
}

class _DeviceDialogState extends State<DeviceDialog> {
  final _address = TextEditingController();
  StreamSubscription<void>? _subscription;
  bool _manual = false;
  bool _busy = false;
  String? _status;
  String? _code;

  @override
  void initState() {
    super.initState();
    _subscription = widget.session.changes.listen((_) => _changed());
    widget.discovery?.addListener(_changed);
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.discovery?.removeListener(_changed);
    unawaited(_subscription?.cancel());
    _address.dispose();
    super.dispose();
  }

  Future<void> _connect(NearbyEndpoint endpoint, {String? id}) async {
    setState(() {
      _busy = true;
      _status = '正在连接…';
      _code = null;
    });
    try {
      await widget.session.pairNearby(
        endpoint,
        expectedId: id,
        onConfirm: (name, code) {
          if (!mounted) return;
          setState(() {
            _status = '请在 $name 核对连接码并允许配对。';
            _code = code;
          });
        },
      );
      if (mounted) setState(() => _status = '配对完成。可在会话的“同步范围”中选择这台设备。');
    } on HttpException {
      if (mounted) setState(() => _status = '对方未接受或配对已过期。请确认两端都已升级并保持解锁。');
    } catch (_) {
      if (mounted) {
        setState(() => _status = '无法连接。请检查两端是否在同一局域网、iPhone 的本地网络权限和 Windows 防火墙。');
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _code = null;
        });
      }
    }
  }

  void _connectManually() {
    final raw = _address.text.trim().split(':');
    final address = InternetAddress.tryParse(raw.first);
    final port = raw.length == 1 ? 53318 : int.tryParse(raw.last);
    if (raw.length > 2 || address == null || !isLanAddress(address) || port == null || port < 1 || port > 65535) {
      setState(() => _status = '请输入对方显示的局域网 IPv4 地址，可附加端口。');
      return;
    }
    unawaited(_connect(NearbyEndpoint([address.address], port)));
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    final discovery = widget.discovery;
    final devices = session.devices;
    final paired = {for (final device in devices.where((device) => device['paired'] == true)) device['id']};
    final nearby = (discovery?.devices ?? const <NearbyDevice>[]).where((device) => !paired.contains(device.id)).toList();
    final online = devices.where((device) => session.isPeerOnline(device['id'] as String)).toList();
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(color: ChatColors.paleGreen, borderRadius: BorderRadius.circular(14)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('本机设备', style: TextStyle(fontSize: 12, color: Color(0xff367a60))),
              Text(session.deviceName, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 18)),
              SelectableText(
                session.networkError ?? session.addresses.map((ip) => '$ip:${session.port}').join('  ·  '),
                style: const TextStyle(fontSize: 12, color: Color(0xff526c61)),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            const Expanded(
              child: Text('附近的设备', style: TextStyle(fontWeight: FontWeight.w600)),
            ),
            TextButton.icon(
              onPressed: discovery == null || _busy ? null : () => unawaited(discovery.refresh()),
              icon: const Icon(Icons.refresh, size: 18),
              label: const Text('刷新'),
            ),
          ],
        ),
        const Text('两端打开 Island 并保持解锁。点击设备后，在对方屏幕上核对连接码并接受。', style: TextStyle(fontSize: 12, color: ChatColors.muted)),
        if (nearby.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(discovery?.error ?? '暂未发现附近设备。', style: const TextStyle(fontSize: 12, color: ChatColors.muted)),
          ),
        for (final device in nearby)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.devices_rounded, color: ChatColors.green),
            title: Text(device.name, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: const Text('未配对'),
            trailing: OutlinedButton(
              onPressed: _busy ? null : () => _connect(device.endpoint, id: device.id),
              child: const Text('连接'),
            ),
          ),
        if (_status != null) Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: Text(_status!)),
        if (_code != null)
          SelectableText(
            _code!,
            style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w700, fontFamily: 'monospace'),
          ),
        TextButton(onPressed: _busy ? null : () => setState(() => _manual = !_manual), child: Text(_manual ? '收起手动连接' : '手动输入 IP')),
        if (_manual) ...[
          TextField(
            controller: _address,
            enabled: !_busy,
            decoration: const InputDecoration(labelText: '对方 IP 或 IP:端口', hintText: '192.168.1.10:53318'),
            onSubmitted: (_) {
              if (!_busy) _connectManually();
            },
          ),
          const SizedBox(height: 8),
          FilledButton(onPressed: _busy ? null : _connectManually, child: const Text('连接')),
        ],
        const Divider(),
        Row(
          children: [
            const Expanded(
              child: Text('在线设备', style: TextStyle(fontWeight: FontWeight.w600)),
            ),
            TextButton(onPressed: () => unawaited(session.syncNow()), child: const Text('立即同步')),
          ],
        ),
        if (online.isEmpty) const Text('当前没有已配对的在线设备。', style: TextStyle(color: ChatColors.muted, fontSize: 12)),
        for (final device in online)
          ListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: Text(device['name'] as String),
            subtitle: Text(session.peerStatus[device['id']] ?? '在线'),
          ),
      ],
    );
    if (widget.embedded) {
      return SingleChildScrollView(padding: const EdgeInsets.fromLTRB(16, 6, 16, 16), child: content);
    }
    return AlertDialog(
      title: const Text('设备与连接'),
      content: SizedBox(width: 460, child: SingleChildScrollView(child: content)),
      actions: [TextButton(onPressed: _busy ? null : () => Navigator.pop(context), child: const Text('完成'))],
    );
  }
}
