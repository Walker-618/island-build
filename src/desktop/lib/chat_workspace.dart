import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lanchat_sync_core/lanchat_sync_core.dart';
import 'package:path/path.dart' as path_util;

import 'app_theme.dart';
import 'attachment_image.dart';
import 'desktop_shell.dart';
import 'conversation_dialog.dart';
import 'message_content.dart';
import 'settings_dialog.dart';
import 'device_dialog.dart';
import 'lan_discovery.dart';
import 'local_settings.dart';
import 'photo_compatibility.dart';
import 'image_clipboard.dart';
import 'attachment_autosave.dart';
import 'attachment_files.dart';
import 'video_viewer.dart';
import 'package:pasteboard/pasteboard.dart';

class ChatWorkspace extends StatefulWidget {
  final LocalVault vault;
  final Future<void> Function() onLock;
  final DesktopShell? shell;
  final DeviceSession? session;
  final LocalSettings? settings;
  final VoidCallback? dismissOverlays;
  const ChatWorkspace({required this.vault, required this.onLock, this.shell, this.session, this.settings, this.dismissOverlays, super.key});
  @override
  State<ChatWorkspace> createState() => _ChatWorkspaceState();
}

class _ChatWorkspaceState extends State<ChatWorkspace> with WidgetsBindingObserver {
  late ChatDocument _document;
  final _input = TextEditingController();
  final _composerFocus = FocusNode();
  final _search = TextEditingController();
  final _scroll = ScrollController();
  bool _favoritesOpen = false;
  AttachmentAutoSave? _autoSave;
  int _roomIndex = 0;
  bool _sending = false;
  bool _locking = false;
  bool _mobileChat = false;
  double _backDrag = 0;
  int _mobileTab = 0;
  bool _picking = false;
  final Map<String, _ComposeDraft> _drafts = {};
  Timer? _draftTimer;
  Completer<void>? _activeMutation;
  Future<void>? _lockFuture;
  StreamSubscription<void>? _sessionChanges;
  LanDiscovery? _discovery;
  Timer? _autoLockTimer;
  DateTime? _hiddenAt;
  String get _roomId => _document.rooms.isEmpty ? '' : _document.rooms[_roomIndex]['id'] as String;
  String _displayRoomName(Map<String, dynamic> room) =>
      (_document.roomPreferences[room['id']] as Map<String, dynamic>?)?['title'] as String? ?? room['name'] as String;
  String get _roomName => _document.rooms.isEmpty ? '' : _displayRoomName(_document.rooms[_roomIndex]);
  _ComposeDraft get _draft => _drafts.putIfAbsent(_roomId, _ComposeDraft.new);

  @override
  void initState() {
    super.initState();
    _document = widget.session?.document ?? ChatDocument.fromSnapshot(widget.vault.snapshot);
    final savedDrafts = widget.vault.snapshot['drafts'] as Map<String, dynamic>? ?? {};
    for (final entry in savedDrafts.entries) {
      _drafts[entry.key] = _ComposeDraft.fromJson(entry.value as Map<String, dynamic>);
    }
    _input.text = _draft.text;
    widget.shell?.onLock = _lock;
    widget.shell?.onVisibilityChanged = _visibilityChanged;
    WidgetsBinding.instance.addObserver(this);
    widget.session?.approvePair = _approvePair;
    final session = widget.session;
    if (widget.settings != null && session != null) {
      final discovery = LanDiscovery(session);
      _discovery = discovery;
      unawaited(discovery.refresh());
    }
    _sessionChanges = widget.session?.changes.listen((_) {
      if (!mounted || _locking || identical(_document, widget.session?.document)) return;
      final selected = _roomId;
      if (selected.isNotEmpty && !widget.session!.document.rooms.any((room) => room['id'] == selected)) {
        widget.dismissOverlays?.call();
      }
      setState(_refreshDocument);
    });
    if (widget.settings != null && session != null && (Platform.isWindows || Platform.isIOS)) {
      _autoSave = AttachmentAutoSave(session, widget.settings!, onError: () => _notice('附件自动保存失败，请检查保存目录和磁盘空间，稍后会重试。'));
    }
    _scrollToLatest();
  }

  void _refreshDocument() {
    final selected = _roomId;
    final previousMessages = selected.isEmpty ? <Map<String, dynamic>>[] : _document.messages(selected);
    _document = widget.session?.document ?? _document;
    final index = _document.rooms.indexWhere((room) => room['id'] == selected);
    _roomIndex = index < 0 ? 0 : index;
    final ids = _document.rooms.map((r) => r['id']).toSet();
    _drafts.removeWhere((key, _) => !ids.contains(key));
    if (index < 0) {
      _mobileChat = false;
      _input.text = _document.rooms.isEmpty ? '' : _draft.text;
    }
    if (index >= 0) {
      final ids = previousMessages.map((message) => message['id']).toSet();
      if (_document.messages(selected).any((message) => !ids.contains(message['id']))) _scrollToLatest();
    }
  }

  void _scrollToLatest() {
    if (_favoritesOpen) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_favoritesOpen && _scroll.hasClients) _scroll.jumpTo(_scroll.position.minScrollExtent);
    });
  }

  Future<bool> _approvePair(Map<String, dynamic> profile) async {
    if (!mounted || _locking || _hiddenAt != null) return false;
    final code = profile['pairCode'] as String?;
    final navigator = Navigator.of(context, rootNavigator: true);
    final route = DialogRoute<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('允许这台设备配对？'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(profile['name'] as String, style: const TextStyle(fontWeight: FontWeight.w600)),
            const SizedBox(height: 12),
            Text(code == null ? '请与另一台设备核对指纹。' : '请核对两端显示的连接码。'),
            const SizedBox(height: 12),
            SelectableText(
              code ?? profile['id'] as String,
              style: TextStyle(fontSize: code == null ? 11 : 19, fontFamily: 'monospace'),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('拒绝')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('接受连接')),
        ],
      ),
    );
    final result = navigator.push(route);
    final timeout = Timer(const Duration(seconds: 29), () {
      if (route.isActive) navigator.removeRoute(route, false);
    });
    try {
      return await result ?? false;
    } finally {
      timeout.cancel();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden || state == AppLifecycleState.paused) {
      _visibilityChanged(false);
    } else if (state == AppLifecycleState.resumed) {
      _visibilityChanged(true);
    }
  }

  void _visibilityChanged(bool visible) {
    if (!mounted || _locking) return;
    if (visible) {
      final hiddenAt = _hiddenAt;
      _hiddenAt = null;
      _autoLockTimer?.cancel();
      if (hiddenAt != null && (widget.shell?.preferences.lockWhenHidden ?? true)) {
        final elapsed = DateTime.now().difference(hiddenAt);
        if (elapsed.isNegative || elapsed >= (widget.settings?.unlockDelay ?? Duration.zero)) {
          unawaited(_autoLock());
          return;
        }
      }
      if (hiddenAt != null) unawaited(_discovery?.refresh());
      if (Platform.isIOS) widget.session?.setAutomaticSyncPaused(false);
      return;
    }
    if (_hiddenAt != null) return;
    _hiddenAt = DateTime.now();
    if (Platform.isIOS) widget.session?.setAutomaticSyncPaused(true);
    if (!(widget.shell?.preferences.lockWhenHidden ?? true)) return;
    final delay = widget.settings?.unlockDelay ?? Duration.zero;
    if (delay == Duration.zero) {
      unawaited(_autoLock());
    } else {
      if (_draftTimer?.isActive ?? false) {
        _draftTimer?.cancel();
        unawaited(_savePendingDrafts());
      }
      _autoLockTimer = Timer(delay, () => unawaited(_autoLock()));
    }
  }

  Future<void> _autoLock() async {
    try {
      await _lock();
    } catch (_) {
      // The lock path already reports a write error and keeps the draft.
    }
  }

  Future<void> _lock() => _lockFuture ??= _lockAndFlush();
  Future<void> _lockAndFlush() async {
    setState(() => _locking = true);
    _autoLockTimer?.cancel();
    // Dismiss album and device routes as well as the underlying workspace.
    // A modal route must never keep decrypted content above the locked gate.
    if (mounted) {
      if (widget.dismissOverlays != null) {
        widget.dismissOverlays!();
      } else {
        Navigator.of(context).popUntil((route) => route.isFirst);
      }
    }
    _draftTimer?.cancel();
    try {
      await _activeMutation?.future;
      await _saveDrafts(force: true);
      await _autoSave?.close();
      await widget.onLock();
    } catch (_) {
      if (mounted) setState(() => _locking = false);
      _lockFuture = null;
      _notice('草稿尚未保存，请检查磁盘空间后重试。');
      rethrow;
    }
  }

  void _notice(String message) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  Map<String, Object?> _draftSnapshot(ChatDocument document, {String? clearDraft}) {
    final roomIds = document.rooms.map((room) => room['id']).toSet();
    return {
      for (final entry in _drafts.entries)
        if (roomIds.contains(entry.key) && entry.key != clearDraft && !entry.value.isEmpty) entry.key: entry.value.toJson(),
    };
  }

  Future<void> _saveDrafts({bool force = false}) async {
    if (!force && (_sending || _locking)) return;
    if (widget.session case final session?) {
      await session.saveDrafts(_draftSnapshot(_document));
    } else {
      await widget.vault.saveDrafts(_draftSnapshot(_document));
    }
  }

  void _draftChanged(String value) {
    _draft.text = value;
    _draftTimer?.cancel();
    _draftTimer = Timer(const Duration(seconds: 3), () => unawaited(_savePendingDrafts()));
  }

  Future<void> _savePendingDrafts() async {
    try {
      await _saveDrafts();
    } catch (_) {
      _notice('草稿暂未写入，请减少附件或检查磁盘空间。');
    }
  }

  void _selectRoom(int index) {
    FocusManager.instance.primaryFocus?.unfocus();
    _draft.text = _input.text;
    setState(() {
      _favoritesOpen = false;
      _roomIndex = index;
      _mobileChat = true;
      _search.clear();
      _input.text = _draft.text;
    });
    _scrollToLatest();
  }

  Future<bool> _persist(ChatDocument Function(ChatDocument latest) action, {String? clearDraft, bool purgeRemovedCopies = false}) async {
    if (_sending || _locking) return false;
    _activeMutation = Completer<void>();
    setState(() => _sending = true);
    try {
      if (widget.session case final session?) {
        await session.mutate((latest) {
          final next = action(latest);
          return next.withDrafts(_draftSnapshot(next, clearDraft: clearDraft));
        }, purgeRemovedCopies: purgeRemovedCopies);
        _document = session.document;
        unawaited(session.syncNow());
      } else {
        final next = action(_document);
        final snapshot = next.withDrafts(_draftSnapshot(next, clearDraft: clearDraft)).snapshot;
        await widget.vault.save(snapshot);
        _document = ChatDocument.fromSnapshot(snapshot);
      }
      _roomIndex = _document.rooms.isEmpty ? 0 : _roomIndex.clamp(0, _document.rooms.length - 1);
      if (clearDraft != null) _drafts.remove(clearDraft);
      final roomIds = _document.rooms.map((room) => room['id']).toSet();
      _drafts.removeWhere((key, _) => !roomIds.contains(key));
      if (mounted && !_locking) setState(() {});
      return true;
    } catch (_) {
      _notice('操作未完成，请检查会话授权、附件限制和可用磁盘空间。原有记录仍保留。');
      return false;
    } finally {
      _activeMutation?.complete();
      _activeMutation = null;
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _send(Map<String, Object?> content) async {
    if (_sending || _locking || _picking || _roomId.isEmpty) return;
    _draftTimer?.cancel();
    final room = _roomId;
    final success = await _persist((latest) => latest.send(room, content), clearDraft: room);
    if (!success || !mounted || _locking) return;
    _input.clear();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients) {
        unawaited(_scroll.animateTo(_scroll.position.minScrollExtent, duration: const Duration(milliseconds: 180), curve: Curves.easeOut));
      }
    });
  }

  Future<void> _sendText() async {
    if (_sending || _picking || _locking || _roomId.isEmpty) return;
    final text = _input.text.trim();
    var items = _draft.attachments;
    if (items.isEmpty) {
      if (text.isNotEmpty) await _send({'kind': 'text', 'text': text});
      return;
    }
    final session = widget.session;
    if (session != null && items.any((item) => item['blob'] == null)) {
      // Move legacy draft attachments into the file store when they are sent.
      final targetRoom = _roomId;
      final converted = <Map<String, dynamic>>[];
      setState(() => _picking = true);
      try {
        for (final item in items.toList()) {
          if (item['blob'] != null) {
            converted.add(item);
            continue;
          }
          var name = item['name'] as String;
          var bytes = base64Decode(item['bytes'] as String);
          if (Platform.isIOS && isHeifPhoto(name, bytes)) {
            final photo = await heifToJpeg(name, bytes);
            name = photo.name;
            bytes = photo.bytes;
          }
          final ref = await session.attachments.stageBytes(bytes);
          converted.add({'name': name, 'size': ref.size, 'isImage': attachmentIsImage(item), 'blob': ref.toJson()});
        }
        if (!mounted || _locking || _roomId != targetRoom) return;
        final draft = _drafts[targetRoom]!;
        draft.attachments
          ..clear()
          ..addAll(converted);
        items = converted;
        await _saveDrafts();
      } catch (_) {
        _notice('无法准备旧草稿中的附件，请检查磁盘空间或重新选择。');
        return;
      } finally {
        if (mounted) setState(() => _picking = false);
      }
      if (!mounted || _locking || _roomId != targetRoom) return;
    }
    await _send({'kind': 'bundle', 'items': items, if (text.isNotEmpty) 'text': text});
  }

  Future<void> _pickFile({bool imagesOnly = false}) async {
    if (_sending || _picking || _roomId.isEmpty) return;
    _composerFocus.unfocus();
    final targetRoom = _roomId;
    final added = <Map<String, dynamic>>[];
    var retained = false;
    setState(() => _picking = true);
    try {
      final result = await FilePicker.pickFiles(
        allowMultiple: true,
        withData: false,
        compressionQuality: 0,
        type: imagesOnly ? FileType.media : FileType.any,
      );
      if (result == null || !mounted || _locking) return;
      final draft = _drafts.putIfAbsent(targetRoom, _ComposeDraft.new);
      for (final selected in result.files) {
        if (!mounted || _locking) return;
        added.add(await _stageSelected(selected, imagesOnly));
      }
      if (!mounted || _locking || !_document.rooms.any((room) => room['id'] == targetRoom)) return;
      setState(() => draft.attachments.addAll(added));
      retained = true;
      await _saveDrafts();
    } catch (_) {
      _notice('无法准备附件，请检查文件权限和可用空间。');
    } finally {
      final store = widget.session?.attachments;
      if (!retained && store != null) {
        for (final item in added) {
          final ref = AttachmentRef.fromItem(item);
          if (ref != null) await store.discard(ref).catchError((Object _) {});
        }
      }
      if (mounted) setState(() => _picking = false);
    }
  }

  Future<void> _pasteClipboard() async {
    if (_picking || _sending || _locking || _roomId.isEmpty) return;
    final room = _roomId;
    try {
      final original = await Pasteboard.image;
      final bytes = original == null ? null : await imageAsPng(original);
      if (!mounted || _locking || _roomId != room) return;
      if (bytes == null && Platform.isWindows) {
        final files = (await Pasteboard.files()).where((name) => imageName(name)).toList();
        if (files.isNotEmpty) {
          await _pasteImageFiles(room, files);
          return;
        }
      }
      if (bytes != null && bytes.isNotEmpty) {
        setState(() => _picking = true);
        try {
          final store = widget.session?.attachments;
          final ref = await store?.stageBytes(bytes);
          if (!mounted || _locking || _roomId != room) {
            if (ref != null) await store!.discard(ref);
            return;
          }
          final item = <String, dynamic>{
            'name': '粘贴图片_${DateTime.now().millisecondsSinceEpoch}.png',
            'size': bytes.length,
            'isImage': true,
            if (ref != null) 'blob': ref.toJson() else 'bytes': base64Encode(bytes),
          };
          setState(() => _draft.attachments.add(item));
          await _saveDrafts();
        } finally {
          if (mounted) setState(() => _picking = false);
        }
        return;
      }
    } catch (_) {
      _notice('未能读取剪贴板图片，请重试。');
    }
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted || _locking || _roomId != room || data?.text == null) return;
    final selection = _input.selection;
    final start = selection.isValid ? selection.start : _input.text.length;
    final end = selection.isValid ? selection.end : start;
    final text = data!.text!;
    _input.value = TextEditingValue(
      text: _input.text.replaceRange(start, end, text),
      selection: TextSelection.collapsed(offset: start + text.length),
    );
    _draftChanged(_input.text);
  }

  Future<void> _pasteImageFiles(String room, List<String> paths) async {
    if (!mounted || _locking || _roomId != room) return;
    final added = <Map<String, dynamic>>[];
    var retained = false;
    setState(() => _picking = true);
    try {
      for (final name in paths) {
        final file = File(name);
        added.add(await _stageSelected(PlatformFile(name: path_util.basename(name), size: await file.length(), path: name), true));
      }
      if (!mounted || _locking || _roomId != room) return;
      setState(() => _draft.attachments.addAll(added));
      retained = true;
      await _saveDrafts();
    } finally {
      final store = widget.session?.attachments;
      if (!retained && store != null) {
        for (final item in added) {
          final ref = AttachmentRef.fromItem(item);
          if (ref != null) await store.discard(ref).catchError((Object _) {});
        }
      }
      if (mounted) setState(() => _picking = false);
    }
  }

  Future<Map<String, dynamic>> _stageSelected(PlatformFile selected, bool imagesOnly) async {
    final store = widget.session?.attachments;
    final file = selected.path == null ? null : File(selected.path!);
    var name = selected.name;
    var bytes = selected.bytes;
    var isImage = !videoName(name) && (imagesOnly || imageName(name));
    if (Platform.isIOS && selected.size <= maxHeifInputBytes && (isImage || heifName(name))) {
      Uint8List header;
      if (bytes != null) {
        header = bytes;
      } else {
        final handle = await file!.open();
        try {
          header = await handle.read(128);
        } finally {
          await handle.close();
        }
      }
      if (isHeifPhoto(name, header)) {
        try {
          final photo = await heifToJpeg(name, bytes ?? await file!.readAsBytes());
          name = photo.name;
          bytes = photo.bytes;
          isImage = true;
        } catch (_) {
          _notice('这张照片将按原格式发送。');
        }
      }
    }
    if (store != null) {
      final ref = bytes == null ? await store.stageFile(file!) : await store.stageBytes(bytes);
      return {'name': name, 'size': ref.size, 'isImage': isImage, 'blob': ref.toJson()};
    }
    final inline = bytes ?? await file!.readAsBytes();
    return {'name': name, 'size': inline.length, 'isImage': isImage, 'bytes': base64Encode(inline)};
  }

  Future<void> _writeExport(File file, Stream<List<int>> bytes) async {
    final sink = file.openWrite();
    try {
      await sink.addStream(bytes);
      await sink.flush();
    } finally {
      await sink.close();
    }
  }

  Future<void> _export(Map<String, dynamic> message, {bool saveAs = false}) async {
    try {
      final name = message['name'] as String;
      final ref = AttachmentRef.fromItem(message);
      final store = widget.session?.attachments;
      if (ref != null && (store == null || !store.has(ref))) {
        _notice('附件还在等待接收，完成后可以另存。');
        return;
      }
      final bytes = ref == null ? base64Decode(message['bytes'] as String) : null;
      final stream = ref == null ? Stream<List<int>>.value(bytes!) : store!.open(ref);
      final mobile = Platform.isIOS || Platform.isAndroid;
      final settings = widget.settings;
      if (!saveAs && settings != null && settings.windowsFiles) {
        final saved = await settings.saveAttachmentStream(name, stream);
        _notice('已保存到 $saved');
        return;
      }
      if (ref != null && Platform.isIOS) {
        final temporary = await Directory.systemTemp.createTemp('lanchat-export-');
        final copy = File(path_util.join(temporary.path, path_util.basename(name)));
        try {
          await _writeExport(copy, stream);
          final saved = await const MethodChannel('lanchat/photos').invokeMethod<bool>('exportFile', copy.path);
          if (saved == true) _notice('文件已另存。');
        } finally {
          if (await copy.exists()) await copy.delete();
          await temporary.delete();
        }
        return;
      }
      final path = await FilePicker.saveFile(dialogTitle: '另存为', fileName: name, bytes: mobile ? bytes : null);
      if (path == null) return;
      if (!mobile) {
        final temporary = File('$path.${randomToken(8)}.part');
        try {
          await _writeExport(temporary, stream);
          await temporary.rename(path);
        } finally {
          if (await temporary.exists()) await temporary.delete();
        }
      }
      _notice('文件已另存。');
    } catch (_) {
      _notice('无法另存文件，请检查目标位置。');
    }
  }

  Future<void> _exportMessage(Map<String, dynamic> message) async {
    final items = messageAttachments(message);
    if (items.length == 1) {
      await _export(items.single, saveAs: true);
      return;
    }
    final item = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('选择要另存的附件'),
        children: items
            .map((item) => SimpleDialogOption(onPressed: () => Navigator.pop(context, item), child: Text(item['name'] as String)))
            .toList(),
      ),
    );
    if (item != null) await _export(item, saveAs: true);
  }

  Future<void> _newRoom() async {
    final known = (_document.snapshot['devices'] as List<dynamic>? ?? [])
        .cast<Map<String, dynamic>>()
        .where((device) => device['paired'] == true || device['trusted'] == true)
        .toList();
    final choice = await showDialog<ConversationChoice>(
      context: context,
      builder: (context) => NewConversationDialog(currentDevice: _document.deviceId, devices: known, session: widget.session),
    );
    if (choice == null || !mounted || _locking) return;
    if (await _persist((latest) => latest.addRoom(choice.name, memberIds: choice.members)) && mounted && !_locking) {
      setState(() {
        _roomIndex = _document.rooms.length - 1;
        _mobileChat = true;
        _input.text = _draft.text;
      });
    }
  }

  Future<void> _deleteRoom(String roomId) async {
    final room = _document.rooms.singleWhere((room) => room['id'] == roomId);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('删除“${room['name']}”？'),
        content: const Text('会话及其中的消息、附件都会删除。已授权设备会在同步时应用此删除，离线设备需等待重新连接。此操作无法撤销。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xffd34e4e)),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('删除会话'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || _locking) return;
    if (await _persist((latest) => latest.deleteRoomForEveryone(roomId)) && mounted && !_locking) {
      setState(() {
        _input.text = _document.rooms.isEmpty ? '' : _draft.text;
        if (_document.rooms.isEmpty) _mobileChat = false;
      });
    }
  }

  Future<void> _roomMenu(String roomId, Offset location) async {
    final pinned = (_document.roomPreferences[roomId] as Map<String, dynamic>?)?['pinned'] == true;
    final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(location & const Size(1, 1), Offset.zero & overlay.size),
      items: [
        PopupMenuItem(value: 'pin', child: Text(pinned ? '取消置顶' : '置顶')),
        const PopupMenuItem(value: 'rename', child: Text('修改标题')),
        const PopupMenuItem(
          value: 'delete',
          child: ListTile(
            dense: true,
            leading: Icon(Icons.delete_outline_rounded, color: Color(0xffd34e4e), size: 18),
            title: Text('删除会话', style: TextStyle(color: Color(0xffd34e4e))),
          ),
        ),
      ],
    );
    if (!mounted) return;
    if (action == 'pin') await _persist((doc) => doc.setRoomPreference(roomId, pinned: !pinned));
    if (action == 'rename' && mounted) {
      final room = _document.rooms.singleWhere((room) => room['id'] == roomId);
      final controller = TextEditingController(text: _displayRoomName(room));
      final title = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('修改会话标题'),
          content: TextField(controller: controller, autofocus: true, maxLength: 40, onSubmitted: (_) => Navigator.pop(context, controller.text)),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(context, controller.text), child: const Text('保存')),
          ],
        ),
      );
      // The dialog route retains the controller during its exit animation.
      await Future<void>.delayed(const Duration(milliseconds: 250));
      controller.dispose();
      if (title != null && title.trim().isNotEmpty && mounted) await _persist((doc) => doc.setRoomPreference(roomId, title: title.trim()));
    }
    if (action == 'delete' && mounted) await _deleteRoom(roomId);
  }

  Future<void> _delete(Map<String, dynamic> message) async {
    final roomId = _roomId;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除这条消息？'),
        content: const Text('此操作面向此会话的所有设备，无法撤销。未连接的设备会在同步后执行删除。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xffd34e4e)),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted || _locking) return;
    await _persist((latest) => latest.deleteForEveryone(roomId, message['id'] as String));
  }

  Future<void> _messageMenu(Map<String, dynamic> message, Offset location) async {
    final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(location & const Size(1, 1), Offset.zero & overlay.size),
      items: [
        const PopupMenuItem(value: 'favorite', child: Text('收藏')),
        if (messageAttachments(message).any(attachmentIsImage)) const PopupMenuItem(value: 'copyImage', child: Text('复制图片')),
        if (Platform.isWindows && messageAttachments(message).isNotEmpty) const PopupMenuItem(value: 'reveal', child: Text('打开所在文件夹')),
        if ((message['text'] ?? '').toString().isNotEmpty)
          const PopupMenuItem(
            value: 'copy',
            child: ListTile(dense: true, leading: Icon(Icons.copy_rounded, size: 18), title: Text('复制')),
          ),
        if (messageAttachments(message).isNotEmpty)
          const PopupMenuItem(
            value: 'export',
            child: ListTile(dense: true, leading: Icon(Icons.download_rounded, size: 18), title: Text('另存为')),
          ),
        const PopupMenuDivider(),
        const PopupMenuItem(
          value: 'delete',
          child: ListTile(
            dense: true,
            leading: Icon(Icons.delete_outline_rounded, size: 18, color: Color(0xffd34e4e)),
            title: Text('删除', style: TextStyle(color: Color(0xffd34e4e))),
          ),
        ),
      ],
    );
    if (!mounted) return;
    if (action == 'favorite') {
      await _favoriteMessage(message);
    }
    if (action == 'copyImage' && mounted) {
      final images = messageAttachments(message).where(attachmentIsImage).toList();
      final image = images.length == 1
          ? images.single
          : await showDialog<Map<String, dynamic>>(
              context: context,
              builder: (context) => SimpleDialog(
                title: const Text('选择要复制的图片'),
                children: images
                    .map((item) => SimpleDialogOption(onPressed: () => Navigator.pop(context, item), child: Text(item['name'] as String)))
                    .toList(),
              ),
            );
      if (image != null && mounted) await copyAttachmentImage(context, image, widget.session);
    }
    if (action == 'copy') await Clipboard.setData(ClipboardData(text: message['text'] as String));
    if (action == 'export') await _exportMessage(message);
    if (action == 'reveal' && mounted) {
      final items = messageAttachments(message);
      final selected = items.length == 1
          ? items.single
          : await showDialog<Map<String, dynamic>>(
              context: context,
              builder: (context) => SimpleDialog(
                title: const Text('选择文件'),
                children: items
                    .map((item) => SimpleDialogOption(onPressed: () => Navigator.pop(context, item), child: Text(item['name'] as String)))
                    .toList(),
              ),
            );
      if (selected != null) await _revealAttachment(selected);
    }
    if (action == 'delete') await _delete(message);
  }

  Future<void> _revealAttachment(Map<String, dynamic> item) async {
    try {
      final settings = widget.settings;
      if (settings == null) throw StateError('No storage directory');
      final file = await savedAttachment(item, widget.session, settings);
      if (Platform.isWindows) {
        final windows = Platform.environment['WINDIR'] ?? r'C:\Windows';
        final result = await Process.run(path_util.join(windows, 'explorer.exe'), ['/select,', path_util.windows.normalize(file.path)]);
        if (result.exitCode != 0 && !await file.exists()) throw StateError('Explorer did not open');
      } else {
        await _export(item, saveAs: true);
      }
    } catch (_) {
      _notice('无法打开文件位置，请确认附件已接收完成且保存目录可用。');
    }
  }

  Future<void> _attachmentMenu(Map<String, dynamic> item, Map<String, dynamic> message, Offset location) async {
    final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(location & const Size(1, 1), Offset.zero & overlay.size),
      items: [
        if (attachmentIsVideo(item)) const PopupMenuItem(value: 'play', child: Text('播放视频')),
        if (Platform.isWindows) const PopupMenuItem(value: 'reveal', child: Text('打开所在文件夹')),
        const PopupMenuItem(value: 'export', child: Text('另存为')),
        const PopupMenuItem(value: 'favorite', child: Text('收藏')),
        const PopupMenuDivider(),
        const PopupMenuItem(
          value: 'delete',
          child: Text('删除', style: TextStyle(color: Color(0xffd34e4e))),
        ),
      ],
    );
    if (!mounted) return;
    if (action == 'play') await showVideoViewer(context, item, widget.session);
    if (action == 'reveal') await _revealAttachment(item);
    if (action == 'export') await _export(item, saveAs: true);
    if (action == 'favorite') await _favoriteMessage(message);
    if (action == 'delete') await _delete(message);
  }

  Future<void> _favoriteAttachmentMenu(Map<String, dynamic> item, Offset location) async {
    final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(location & const Size(1, 1), Offset.zero & overlay.size),
      items: [
        if (Platform.isWindows) const PopupMenuItem(value: 'reveal', child: Text('打开所在文件夹')),
        const PopupMenuItem(value: 'export', child: Text('另存为')),
      ],
    );
    if (action == 'reveal') await _revealAttachment(item);
    if (action == 'export') await _export(item, saveAs: true);
  }

  Future<void> _favoriteMessage(Map<String, dynamic> message) async {
    final room = _roomId;
    final title = _roomName;
    if (await _persist((doc) => doc.favoriteMessage(room, title, message))) _notice('已加入收藏');
  }

  Future<void> _devices() async {
    final session = widget.session;
    if (session == null) {
      _notice('请从应用入口解锁后使用设备连接。');
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (_) => DeviceDialog(session: session, discovery: _discovery),
    );
  }

  Future<void> _roomMembers() async {
    if (_roomId.isEmpty) return;
    final roomId = _roomId;
    final room = _document.rooms[_roomIndex];
    if (room['ownerId'] != null && room['ownerId'] != _document.deviceId) {
      _notice('请在创建此会话的设备上调整同步范围。');
      return;
    }
    final choice = await showDialog<ConversationChoice>(
      context: context,
      builder: (_) => NewConversationDialog(
        currentDevice: _document.deviceId,
        devices: (_document.snapshot['devices'] as List<dynamic>? ?? []).cast<Map<String, dynamic>>(),
        session: widget.session,
        initialName: room['name'] as String,
        initialMembers: (room['memberIds'] as List<dynamic>).cast<String>(),
      ),
    );
    if (choice == null || !mounted || _locking) return;
    await _persist((latest) {
      final raw = latest.snapshot;
      final target = (raw['rooms']! as List<dynamic>).cast<Map<String, dynamic>>().singleWhere((r) => r['id'] == roomId);
      target['name'] = choice.name;
      target['memberIds'] = choice.members;
      return ChatDocument.fromSnapshot(raw);
    }, purgeRemovedCopies: true);
  }

  @override
  void dispose() {
    unawaited(_autoSave?.close());
    WidgetsBinding.instance.removeObserver(this);
    _draftTimer?.cancel();
    unawaited(_sessionChanges?.cancel());
    widget.session?.approvePair = null;
    widget.shell?.onLock = widget.onLock;
    widget.shell?.onVisibilityChanged = null;
    _autoLockTimer?.cancel();
    _discovery?.dispose();
    _composerFocus.dispose();
    _input.dispose();
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  String _clock(Object? raw) {
    final date = DateTime.tryParse(raw.toString())?.toLocal();
    if (date == null) return '';
    return '${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';
  }

  Widget _avatar(int index, {double size = 42}) {
    const colors = [Color(0xffe5f3ed), Color(0xffe8edf9), Color(0xfffbefe0)];
    const icons = [Icons.lock_outline_rounded, Icons.work_outline_rounded, Icons.swap_horiz_rounded];
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(color: colors[index % 3], borderRadius: BorderRadius.circular(12)),
      child: Icon(icons[index % 3], size: size * .49, color: [ChatColors.green, const Color(0xff778bd0), const Color(0xffc49b59)][index % 3]),
    );
  }

  Widget _rail() => Container(
    width: 72,
    color: const Color(0xffedf2ef),
    padding: const EdgeInsets.symmetric(vertical: 20),
    child: Column(
      children: [
        const BrandMark(size: 37),
        const SizedBox(height: 38),
        Container(
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(12)),
          child: IconButton(
            tooltip: '消息',
            onPressed: () => setState(() {
              _mobileChat = false;
              _favoritesOpen = false;
            }),
            icon: const Icon(Icons.chat_bubble_outline_rounded, color: ChatColors.green),
          ),
        ),
        const SizedBox(height: 12),
        if (Platform.isWindows) ...[
          IconButton(
            tooltip: '收藏',
            onPressed: () {
              _composerFocus.unfocus();
              setState(() => _favoritesOpen = true);
            },
            icon: Icon(_favoritesOpen ? Icons.star_rounded : Icons.star_border_rounded, color: _favoritesOpen ? ChatColors.green : null),
          ),
          const SizedBox(height: 12),
        ],
        IconButton(tooltip: '设备', onPressed: _devices, icon: const Icon(Icons.devices_rounded)),
        const Spacer(),
        IconButton(tooltip: '锁定', onPressed: _sending ? null : _lock, icon: const Icon(Icons.lock_outline_rounded)),
        const SizedBox(height: 10),
        IconButton(
          tooltip: '设置',
          onPressed: () => showAppSettings(context, widget.shell, settings: widget.settings, vault: widget.vault),
          icon: const Icon(Icons.tune_rounded),
        ),
        const SizedBox(height: 16),
        const Text('V1', style: TextStyle(color: ChatColors.muted, fontSize: 11)),
      ],
    ),
  );

  Widget _conversations({bool mobile = false}) => Container(
    color: Colors.white,
    child: Column(
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(22, mobile ? 12 : 22, 14, 12),
          child: Row(
            children: [
              if (mobile) ...[const BrandMark(size: 33), const SizedBox(width: 12)],
              Expanded(
                child: Text(mobile ? 'Chat' : '消息', style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w600)),
              ),
              if (mobile)
                IconButton(tooltip: '收藏', onPressed: () => setState(() => _favoritesOpen = true), icon: const Icon(Icons.star_border_rounded)),
              IconButton(tooltip: '新建会话', onPressed: _sending ? null : _newRoom, icon: const Icon(Icons.add_circle_outline_rounded)),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 0, 18, 18),
          child: TextField(
            controller: _search,
            onChanged: (_) => setState(() {}),
            decoration: const InputDecoration(
              hintText: '搜索消息或文件',
              prefixIcon: Icon(Icons.search_rounded, size: 19),
              isDense: true,
              contentPadding: EdgeInsets.all(11),
            ),
          ),
        ),
        Expanded(
          child: ListView.builder(
            itemCount: _document.rooms.length,
            padding: EdgeInsets.symmetric(horizontal: mobile ? 16 : 10),
            itemBuilder: (context, i) {
              final ordered = [..._document.rooms]
                ..sort((a, b) {
                  final ap = (_document.roomPreferences[a['id']] as Map<String, dynamic>?)?['pinned'] == true;
                  final bp = (_document.roomPreferences[b['id']] as Map<String, dynamic>?)?['pinned'] == true;
                  return ap == bp ? _document.rooms.indexOf(a).compareTo(_document.rooms.indexOf(b)) : (ap ? -1 : 1);
                });
              final room = ordered[i];
              final roomIndex = _document.rooms.indexWhere((entry) => entry['id'] == room['id']);
              final pinned = (_document.roomPreferences[room['id']] as Map<String, dynamic>?)?['pinned'] == true;
              final messages = _document.messages(room['id'] as String);
              final last = messages.lastOrNull;
              return Padding(
                padding: const EdgeInsets.only(bottom: 5),
                child: Material(
                  color: mobile
                      ? ChatColors.canvas
                      : !_favoritesOpen && _roomIndex == roomIndex
                      ? ChatColors.paleGreen
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(10),
                  child: GestureDetector(
                    onLongPressStart: _sending ? null : (details) => unawaited(_roomMenu(room['id'] as String, details.globalPosition)),
                    child: InkWell(
                      key: ValueKey('room-${room['id']}'),
                      borderRadius: BorderRadius.circular(10),
                      onSecondaryTapDown: _sending ? null : (details) => unawaited(_roomMenu(room['id'] as String, details.globalPosition)),
                      onTap: _sending ? null : () => _selectRoom(roomIndex),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 15),
                        child: Row(
                          children: [
                            _avatar(i),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          _displayRoomName(room),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                                        ),
                                      ),
                                      if (pinned) const Icon(Icons.push_pin_rounded, size: 13, color: ChatColors.green),
                                      Text(_clock(last?['time']), style: const TextStyle(fontSize: 10, color: ChatColors.muted)),
                                    ],
                                  ),
                                  const SizedBox(height: 5),
                                  Text(
                                    last == null ? '消息和文件，随手发送' : messageSummary(last),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 12, color: ChatColors.muted),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
        if (!mobile)
          Container(
            margin: const EdgeInsets.all(18),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: ChatColors.canvas, borderRadius: BorderRadius.circular(10)),
            child: const Row(
              children: [
                Icon(Icons.shield_outlined, size: 17, color: ChatColors.green),
                SizedBox(width: 8),
                Text('你的记录，端侧加密', style: TextStyle(fontSize: 11, color: ChatColors.muted)),
              ],
            ),
          ),
      ],
    ),
  );

  Widget _draftAttachments(bool narrow) => SizedBox(
    key: const ValueKey('pending-attachments'),
    height: narrow ? 68 : 100,
    child: ListView.separated(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(vertical: 7),
      itemCount: _draft.attachments.length,
      separatorBuilder: (_, index) => const SizedBox(width: 9),
      itemBuilder: (context, index) {
        final item = _draft.attachments[index];
        return Container(
          key: ObjectKey(item),
          width: narrow ? 62 : 88,
          decoration: BoxDecoration(
            color: ChatColors.canvas,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: ChatColors.border),
          ),
          child: Stack(
            children: [
              Positioned.fill(
                child: Padding(
                  padding: const EdgeInsets.all(5),
                  child: Column(
                    children: [
                      Expanded(
                        child: attachmentIsImage(item)
                            ? attachmentPreview(
                                item: item,
                                session: widget.session,
                                cacheWidth: 256,
                                fit: BoxFit.cover,
                                errorBuilder: (_, error, stack) => const Icon(Icons.image_outlined),
                              )
                            : Icon(attachmentIsVideo(item) ? Icons.play_circle_outline_rounded : Icons.description_outlined, color: ChatColors.green),
                      ),
                      const SizedBox(height: 3),
                      Text(item['name'] as String, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 9)),
                    ],
                  ),
                ),
              ),
              Positioned(
                top: 0,
                right: 0,
                child: IconButton(
                  tooltip: '移除附件 ${index + 1}',
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints(minWidth: 23, minHeight: 23),
                  padding: EdgeInsets.zero,
                  onPressed: _sending || _picking
                      ? null
                      : () {
                          setState(() => _draft.attachments.removeAt(index));
                          _draftChanged(_input.text);
                        },
                  icon: const Icon(Icons.cancel_rounded, size: 19, color: Color(0xff78857f)),
                ),
              ),
            ],
          ),
        );
      },
    ),
  );

  Widget _bubble(Map<String, dynamic> message) {
    final text = message['kind'] == 'text';
    final author = (message['_proof'] as Map<String, dynamic>?)?['author'];
    final other = author != null && author != _document.deviceId;
    final matches = (widget.session?.devices ?? <Map<String, dynamic>>[]).where((d) => d['id'] == author);
    final sender = other ? (matches.isEmpty ? '另一台设备' : matches.first['name'] as String) : '我';
    return Padding(
      key: ValueKey('bubble-${message['id']}'),
      padding: const EdgeInsets.only(bottom: 22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Padding(
            padding: const EdgeInsets.only(right: 48, bottom: 7),
            child: Text('$sender · ${_clock(message['time'])}', style: const TextStyle(color: ChatColors.muted, fontSize: 11)),
          ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              Flexible(
                child: GestureDetector(
                  key: ValueKey('message-${message['id']}'),
                  onSecondaryTapUp: _sending ? null : (event) => unawaited(_messageMenu(message, event.globalPosition)),
                  onLongPressStart: _sending ? null : (event) => unawaited(_messageMenu(message, event.globalPosition)),
                  child: Container(
                    constraints: const BoxConstraints(maxWidth: 560),
                    padding: const EdgeInsets.all(15),
                    decoration: BoxDecoration(
                      color: text ? ChatColors.bubble : Colors.white,
                      borderRadius: const BorderRadius.only(
                        topLeft: Radius.circular(14),
                        bottomLeft: Radius.circular(14),
                        bottomRight: Radius.circular(14),
                        topRight: Radius.circular(3),
                      ),
                      border: text ? null : Border.all(color: ChatColors.border),
                    ),
                    child: MessageContent(
                      message: message,
                      onExport: _export,
                      session: widget.session,
                      onContextMenu: (position) => _messageMenu(message, position),
                      onFavorite: () => _favoriteMessage(message),
                      onDelete: () => _delete(message),
                      onAttachmentMenu: (item, position) => _attachmentMenu(item, message, position),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(color: const Color(0xffd5e8de), borderRadius: BorderRadius.circular(10)),
                child: const Icon(Icons.person_outline_rounded, color: Color(0xff6b9a82), size: 20),
              ),
            ],
          ),
          if (widget.session == null || !messageAttachments(message).any((item) => item['blob'] != null))
            const Padding(
              padding: EdgeInsets.only(top: 5, right: 48),
              child: Text('已存于本机', style: TextStyle(color: ChatColors.muted, fontSize: 10)),
            ),
        ],
      ),
    );
  }

  Widget _composerInput(bool mobile) {
    final field = TextField(
      key: const ValueKey('composer'),
      groupId: _composerFocus,
      focusNode: _composerFocus,
      controller: _input,
      onChanged: _draftChanged,
      onTapOutside: (_) => _composerFocus.unfocus(),
      contextMenuBuilder: (context, state) => AdaptiveTextSelectionToolbar.buttonItems(
        anchors: state.contextMenuAnchors,
        buttonItems: [
          ...state.contextMenuButtonItems.map(
            (item) => item.type == ContextMenuButtonType.paste
                ? ContextMenuButtonItem(
                    type: ContextMenuButtonType.paste,
                    onPressed: () {
                      state.hideToolbar();
                      unawaited(_pasteClipboard());
                    },
                  )
                : item,
          ),
          if (Platform.isIOS)
            ContextMenuButtonItem(
              label: '粘贴图片',
              onPressed: () {
                state.hideToolbar();
                unawaited(_pasteClipboard());
              },
            ),
        ],
      ),
      enabled: !_sending && !_picking,
      minLines: mobile ? 1 : 2,
      maxLines: mobile ? 3 : 4,
      decoration: InputDecoration(
        hintText: mobile ? '发消息' : '发送消息，或选择图片和文件…',
        filled: mobile,
        isDense: mobile,
        contentPadding: mobile ? const EdgeInsets.symmetric(horizontal: 11, vertical: 9) : const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
        enabledBorder: mobile ? null : InputBorder.none,
        focusedBorder: mobile ? null : InputBorder.none,
        border: mobile ? null : InputBorder.none,
      ),
    );
    if (mobile) return field;
    return Shortcuts(
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.keyV, control: true): _PasteImageIntent(),
      },
      child: Actions(
        actions: {
          _PasteImageIntent: CallbackAction<_PasteImageIntent>(
            onInvoke: (_) {
              unawaited(_pasteClipboard());
              return null;
            },
          ),
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              unawaited(_sendText());
              return null;
            },
          ),
        },
        child: field,
      ),
    );
  }

  Widget _composer(bool mobile) {
    final disabled = _sending || _picking;
    final iconSize = mobile ? const BoxConstraints.tightFor(width: 36, height: 44) : null;
    final photo = IconButton(
      tooltip: '添加图片',
      constraints: iconSize,
      onPressed: disabled ? null : () => _pickFile(imagesOnly: true),
      icon: const Icon(Icons.add_photo_alternate_outlined),
    );
    final file = IconButton(
      tooltip: '添加附件',
      constraints: iconSize,
      onPressed: disabled ? null : _pickFile,
      icon: const Icon(Icons.attach_file_rounded),
    );
    final send = FilledButton(
      onPressed: disabled ? null : _sendText,
      style: mobile
          ? FilledButton.styleFrom(
              minimumSize: const Size(52, 38),
              padding: const EdgeInsets.symmetric(horizontal: 10),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            )
          : null,
      child: Text(_sending ? '发送中…' : '发送'),
    );
    return TextFieldTapRegion(
      groupId: _composerFocus,
      child: Container(
        key: const ValueKey('compose-bar'),
        padding: mobile ? const EdgeInsets.fromLTRB(6, 4, 10, 5) : const EdgeInsets.fromLTRB(20, 10, 20, 14),
        decoration: const BoxDecoration(
          color: Colors.white,
          border: Border(top: BorderSide(color: ChatColors.border)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!mobile)
              Row(
                children: [
                  photo,
                  file,
                  const Spacer(),
                  const Icon(Icons.lock_outline_rounded, size: 12, color: ChatColors.muted),
                  const SizedBox(width: 4),
                  const Text('端侧加密', style: TextStyle(fontSize: 10, color: ChatColors.muted)),
                ],
              ),
            if (_draft.attachments.isNotEmpty) _draftAttachments(mobile),
            if (_picking) const Padding(padding: EdgeInsets.symmetric(vertical: 4), child: LinearProgressIndicator(minHeight: 2)),
            if (mobile)
              Row(
                children: [
                  photo,
                  file,
                  const SizedBox(width: 3),
                  Expanded(child: _composerInput(true)),
                  const SizedBox(width: 8),
                  send,
                ],
              )
            else ...[
              _composerInput(false),
              Row(
                children: [
                  const Text('Enter 发送 · Shift + Enter 换行', style: TextStyle(fontSize: 10, color: ChatColors.muted)),
                  const Spacer(),
                  send,
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  void _backToConversations() {
    _composerFocus.unfocus();
    setState(() => _mobileChat = false);
  }

  Widget _chat(bool narrow) {
    if (_document.rooms.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const BrandMark(size: 56),
            const SizedBox(height: 20),
            const Text('开启一段新的对话', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
            const SizedBox(height: 10),
            const Text('创建会话，选择你要同步的设备', style: TextStyle(color: ChatColors.muted)),
            const SizedBox(height: 24),
            FilledButton.icon(onPressed: _newRoom, icon: const Icon(Icons.add_rounded), label: const Text('新建会话')),
          ],
        ),
      );
    }
    final query = _search.text.toLowerCase();
    final history = _document.messages(_roomId);
    final messages = query.isEmpty ? history : history.where((m) => messageSearchText(m).toLowerCase().contains(query)).toList();
    return Column(
      children: [
        Container(
          height: narrow ? 58 : 80,
          padding: EdgeInsets.symmetric(horizontal: narrow ? 5 : 24),
          decoration: const BoxDecoration(
            color: Colors.white,
            border: Border(bottom: BorderSide(color: ChatColors.border)),
          ),
          child: Row(
            children: [
              if (narrow) IconButton(tooltip: '返回会话', onPressed: _backToConversations, icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 18)),
              _avatar(_roomIndex, size: narrow ? 33 : 38),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _roomName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 2),
                    Row(
                      children: [
                        const Icon(Icons.circle, size: 5, color: ChatColors.green),
                        const SizedBox(width: 5),
                        Flexible(
                          child: Text(
                            (_document.rooms[_roomIndex]['memberIds'] as List<dynamic>).length > 1
                                ? '${(_document.rooms[_roomIndex]['memberIds'] as List<dynamic>).length} 台授权设备 · 局域网同步'
                                : '仅当前设备',
                            style: const TextStyle(fontSize: 11, color: ChatColors.muted),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              IconButton(tooltip: '同步范围', onPressed: _roomMembers, icon: const Icon(Icons.devices_rounded)),
              PopupMenuButton<String>(
                tooltip: '会话菜单',
                icon: const Icon(Icons.more_horiz_rounded),
                onSelected: (value) {
                  if (value == 'settings') showAppSettings(context, widget.shell, settings: widget.settings, vault: widget.vault);
                  if (value == 'lock') unawaited(_lock());
                },
                itemBuilder: (_) => const [PopupMenuItem(value: 'settings', child: Text('设置')), PopupMenuItem(value: 'lock', child: Text('锁定'))],
              ),
            ],
          ),
        ),
        Expanded(
          child: Container(
            key: const ValueKey('chat-timeline'),
            color: ChatColors.canvas,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              supportedDevices: const {PointerDeviceKind.touch},
              onHorizontalDragStart: narrow ? (_) => _backDrag = 0 : null,
              onHorizontalDragUpdate: narrow ? (details) => _backDrag += details.delta.dx : null,
              onHorizontalDragEnd: narrow
                  ? (details) {
                      if (_backDrag >= 64 || (_backDrag >= 30 && (details.primaryVelocity ?? 0) >= 450)) _backToConversations();
                    }
                  : null,
              child: messages.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 74,
                            height: 74,
                            decoration: BoxDecoration(color: const Color(0xffedf3ef), borderRadius: BorderRadius.circular(25)),
                            child: const Icon(Icons.forum_outlined, size: 30, color: Color(0xff9eb5a8)),
                          ),
                          const SizedBox(height: 20),
                          Text(
                            query.isEmpty ? '从一条消息开始' : '没有找到相关消息',
                            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w500, color: ChatColors.ink),
                          ),
                          const SizedBox(height: 8),
                          const Text('文字、图片、文件，都可以放在这里', style: TextStyle(fontSize: 12, color: ChatColors.muted)),
                        ],
                      ),
                    )
                  : ListView.builder(
                      controller: _scroll,
                      reverse: true,
                      keyboardDismissBehavior: narrow ? ScrollViewKeyboardDismissBehavior.onDrag : ScrollViewKeyboardDismissBehavior.manual,
                      itemCount: messages.length,
                      padding: EdgeInsets.symmetric(horizontal: narrow ? 12 : 28, vertical: narrow ? 16 : 28),
                      itemBuilder: (_, i) => _bubble(messages[messages.length - 1 - i]),
                    ),
            ),
          ),
        ),
        _composer(narrow),
      ],
    );
  }

  Widget _mobilePage(String title, Widget content) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 12, 16, 12),
        child: Text(title, style: const TextStyle(fontSize: 25, fontWeight: FontWeight.w600)),
      ),
      Expanded(child: content),
    ],
  );

  Widget _favorites() {
    final query = _search.text.toLowerCase();
    final entries = _document.favorites.reversed
        .where(
          (entry) =>
              query.isEmpty || '${entry['sourceTitle']} ${messageSearchText(entry['message'] as Map<String, dynamic>)}'.toLowerCase().contains(query),
        )
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.all(24),
          color: Colors.white,
          child: const Row(
            children: [
              Icon(Icons.star_rounded, color: ChatColors.green),
              SizedBox(width: 12),
              Text('收藏', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
              SizedBox(width: 14),
              Text('保存在本机', style: TextStyle(color: ChatColors.muted, fontSize: 12)),
            ],
          ),
        ),
        Expanded(
          child: entries.isEmpty
              ? const Center(child: Text('在消息上右键，选择「收藏」'))
              : ListView.builder(
                  padding: const EdgeInsets.all(24),
                  itemCount: entries.length,
                  itemBuilder: (context, index) {
                    final entry = entries[index];
                    final message = entry['message'] as Map<String, dynamic>;
                    return Container(
                      key: ValueKey('favorite-${entry['id']}'),
                      margin: const EdgeInsets.only(bottom: 16),
                      padding: const EdgeInsets.all(18),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: ChatColors.border),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  '${entry['sourceTitle']} · 消息 ${_dateTime(message['time'])}',
                                  style: const TextStyle(color: ChatColors.muted, fontSize: 12),
                                ),
                              ),
                              IconButton(
                                tooltip: '取消收藏',
                                icon: const Icon(Icons.star_rounded, color: ChatColors.green),
                                onPressed: _sending ? null : () => _persist((doc) => doc.removeFavorite(entry['id'] as String)),
                              ),
                            ],
                          ),
                          MessageContent(
                            message: message,
                            onExport: _export,
                            session: widget.session,
                            onAttachmentMenu: (item, position) => _favoriteAttachmentMenu(item, position),
                          ),
                          const SizedBox(height: 8),
                          Text('收藏于 ${_dateTime(entry['savedAt'])}', style: const TextStyle(color: ChatColors.muted, fontSize: 11)),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  String _dateTime(Object? value) {
    final date = DateTime.tryParse(value.toString())?.toLocal();
    if (date == null) return '';
    return '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')} ${_clock(value)}';
  }

  Widget _mobileWorkspace() {
    if (_favoritesOpen) {
      return Scaffold(
        body: SafeArea(
          child: Column(
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: IconButton(
                  tooltip: '返回消息',
                  onPressed: () => setState(() => _favoritesOpen = false),
                  icon: const Icon(Icons.arrow_back_ios_new_rounded),
                ),
              ),
              Expanded(child: _favorites()),
            ],
          ),
        ),
      );
    }
    if (_mobileChat) return Scaffold(body: SafeArea(child: _chat(true)));
    final session = widget.session;
    return Scaffold(
      backgroundColor: ChatColors.canvas,
      body: SafeArea(
        bottom: false,
        child: IndexedStack(
          index: _mobileTab,
          children: [
            _conversations(mobile: true),
            _mobilePage(
              '发现',
              session == null ? const Center(child: Text('局域网服务暂不可用')) : DeviceDialog(session: session, discovery: _discovery, embedded: true),
            ),
            _mobilePage('设置', AppSettingsPanel(shell: widget.shell, settings: widget.settings, vault: widget.vault, embedded: true, onLock: _lock)),
          ],
        ),
      ),
      bottomNavigationBar: NavigationBar(
        height: 64,
        backgroundColor: Colors.white,
        indicatorColor: ChatColors.paleGreen,
        selectedIndex: _mobileTab,
        onDestinationSelected: (index) {
          FocusManager.instance.primaryFocus?.unfocus();
          setState(() => _mobileTab = index);
          if (index == 1) unawaited(_discovery?.refresh());
        },
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.chat_bubble_outline_rounded),
            selectedIcon: Icon(Icons.chat_bubble_rounded, color: ChatColors.green),
            label: 'Chat',
          ),
          NavigationDestination(
            icon: Icon(Icons.radar_rounded),
            selectedIcon: Icon(Icons.radar_rounded, color: ChatColors.green),
            label: '发现',
          ),
          NavigationDestination(
            icon: Icon(Icons.settings_outlined),
            selectedIcon: Icon(Icons.settings_rounded, color: ChatColors.green),
            label: '设置',
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_locking) return const Scaffold(body: Center(child: BrandMark(size: 54)));
    if (Platform.isIOS || Platform.isAndroid || MediaQuery.sizeOf(context).width < 760) return _mobileWorkspace();
    return Scaffold(
      body: SafeArea(
        child: Row(
          children: [
            _rail(),
            SizedBox(width: 278, child: _conversations()),
            const VerticalDivider(width: 1, color: ChatColors.border),
            Expanded(child: _favoritesOpen ? _favorites() : _chat(false)),
          ],
        ),
      ),
    );
  }
}

class _PasteImageIntent extends Intent {
  const _PasteImageIntent();
}

class _ComposeDraft {
  String text = '';
  final List<Map<String, dynamic>> attachments = [];
  _ComposeDraft();
  factory _ComposeDraft.fromJson(Map<String, dynamic> data) => _ComposeDraft()
    ..text = (data['text'] ?? '').toString()
    ..attachments.addAll((data['attachments'] as List<dynamic>? ?? []).cast<Map<String, dynamic>>());
  bool get isEmpty => text.isEmpty && attachments.isEmpty;
  Map<String, Object?> toJson() => {'text': text, 'attachments': attachments};
}
