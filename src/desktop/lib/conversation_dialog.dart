import 'package:flutter/material.dart';
import 'package:lanchat_sync_core/lanchat_sync_core.dart';
import 'app_theme.dart';

class ConversationChoice {
  final String name;
  final List<String> members;
  ConversationChoice(this.name, this.members);
}

class NewConversationDialog extends StatefulWidget {
  final String currentDevice;
  final List<Map<String, dynamic>> devices;
  final String? initialName;
  final List<String>? initialMembers;
  final DeviceSession? session;
  const NewConversationDialog({required this.currentDevice, required this.devices, this.initialName, this.initialMembers, this.session, super.key});
  @override
  State<NewConversationDialog> createState() => _NewConversationDialogState();
}

class _NewConversationDialogState extends State<NewConversationDialog> {
  final _name = TextEditingController();
  late final Set<String> _members = {...?widget.initialMembers, widget.currentDevice};
  bool _showHidden = false;
  bool _addingDevices = false;
  List<Map<String, dynamic>> get _devices => widget.session?.devices ?? widget.devices;
  @override
  void initState() {
    super.initState();
    _name.text = widget.initialName ?? '';
  }

  Future<void> _submit() async {
    final name = _name.text.trim();
    if (name.isEmpty) return;
    final removed = (widget.initialMembers ?? const <String>[]).where((id) => !_members.contains(id)).toList();
    if (removed.isNotEmpty) {
      final names = removed.map((id) => _devices.where((device) => device['id'] == id).firstOrNull?['name'] as String? ?? '设备').join('、');
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('移除会话设备？'),
          content: Text('$names 下次同步时将删除本会话及应用内的聊天记录和附件。其他成员的会话会保留。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('确认移除')),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    if (mounted) Navigator.pop(context, ConversationChoice(name, _members.toList()));
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.initialName == null ? '新建会话' : '同步范围'),
    content: SizedBox(
      width: 380,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _name,
              autofocus: widget.initialName == null,
              maxLength: 40,
              decoration: const InputDecoration(hintText: '例如：灵感、工作资料、随手记'),
              onSubmitted: (_) => _submit(),
            ),
            const SizedBox(height: 20),
            const Text('同步设备', style: TextStyle(fontWeight: FontWeight.w600)),
            const CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: true,
              onChanged: null,
              title: Text('当前设备'),
              subtitle: Text('此会话会保留在当前设备上'),
            ),
            StreamBuilder<void>(stream: widget.session?.changes, builder: (context, _) => _deviceLists()),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
      FilledButton(onPressed: _submit, child: Text(widget.initialName == null ? '创建' : '应用')),
    ],
  );

  Widget _deviceLists() {
    final selecting = widget.initialName == null || _addingDevices;
    final devices = _devices.where(
      (device) => selecting || _members.contains(device['id']) || (widget.initialMembers?.contains(device['id']) ?? false),
    );
    final online = devices.where((d) => widget.session?.isPeerOnline(d['id'] as String) ?? true).toList();
    final onlineIds = online.map((d) => d['id']).toSet();
    final hidden = devices.where((d) => !onlineIds.contains(d['id'])).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SegmentedButton<bool>(
          segments: [
            ButtonSegment(value: false, label: Text('在线 ${online.length}')),
            ButtonSegment(value: true, label: Text('隐藏 ${hidden.length}')),
          ],
          selected: {_showHidden},
          onSelectionChanged: (selected) => setState(() => _showHidden = selected.single),
        ),
        const SizedBox(height: 8),
        if (widget.initialName != null)
          TextButton.icon(
            onPressed: () => setState(() => _addingDevices = !_addingDevices),
            icon: Icon(_addingDevices ? Icons.check_rounded : Icons.add_rounded),
            label: Text(_addingDevices ? '仅显示会话设备' : '添加设备'),
          ),
        if (_showHidden) ...[
          if (hidden.isEmpty) Text(selecting ? '没有已识别的离线设备。' : '本会话没有离线设备。', style: const TextStyle(color: ChatColors.muted)),
          for (final device in hidden)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(device['name'] as String),
              subtitle: Text(
                _members.contains(device['id'])
                    ? '离线 · 在同步范围内'
                    : (widget.initialMembers?.contains(device['id']) ?? false)
                    ? '应用后移除'
                    : '离线 · 未加入本会话',
              ),
              trailing: TextButton(
                onPressed: () => setState(() {
                  final id = device['id'] as String;
                  if (!_members.remove(id)) _members.add(id);
                }),
                child: Text(
                  _members.contains(device['id'])
                      ? '移除'
                      : (widget.initialMembers?.contains(device['id']) ?? false)
                      ? '撤销'
                      : '加入',
                ),
              ),
            ),
        ] else ...[
          if (online.isEmpty) Text(selecting ? '当前没有在线设备。' : '本会话没有在线设备。', style: const TextStyle(color: ChatColors.muted)),
          for (final device in online)
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(device['name'] as String),
              value: _members.contains(device['id']),
              onChanged: (value) => setState(() {
                final id = device['id'] as String;
                if (value == true) {
                  _members.add(id);
                } else {
                  _members.remove(id);
                }
              }),
            ),
        ],
        const SizedBox(height: 6),
        Text(selecting ? '加入设备后会同步此会话的全部历史。' : '这里只显示此会话的设备。要加入其他设备，请点「添加设备」。', style: const TextStyle(color: ChatColors.muted, fontSize: 12)),
      ],
    );
  }
}
