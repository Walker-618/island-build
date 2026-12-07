import 'dart:io';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lanchat_sync_core/lanchat_sync_core.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path/path.dart' as path;

import 'attachment_files.dart';

Future<void> showVideoViewer(BuildContext context, Map<String, dynamic> item, DeviceSession? session) => showDialog<void>(
  context: context,
  useSafeArea: false,
  builder: (_) => _VideoViewer(item: item, session: session),
);

class _VideoViewer extends StatefulWidget {
  final Map<String, dynamic> item;
  final DeviceSession? session;
  const _VideoViewer({required this.item, this.session});
  @override
  State<_VideoViewer> createState() => _VideoViewerState();
}

class _VideoViewerState extends State<_VideoViewer> with WidgetsBindingObserver {
  Player? _player;
  VideoController? _controller;
  Directory? _temporary;
  String? _error;
  double? _progress;
  bool _closing = false;
  StreamSubscription<String>? _errors;
  late final Future<void> _loading = _load();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_loading);
  }

  Future<void> _load() async {
    try {
      MediaKit.ensureInitialized();
      final folder = await Directory.systemTemp.createTemp('island-playback-');
      _temporary = folder;
      final file = File(path.join(folder.path, path.basename(widget.item['name'] as String)));
      final size = widget.item['size'] as int;
      var written = 0;
      var lastUpdate = DateTime.now();
      final sink = file.openWrite();
      try {
        await sink.addStream(
          attachmentBytes(widget.item, widget.session).map((chunk) {
            if (_closing) throw StateError('Playback closed');
            written += chunk.length;
            final now = DateTime.now();
            if (mounted && now.difference(lastUpdate).inMilliseconds >= 150) {
              lastUpdate = now;
              setState(() => _progress = size == 0 ? 1 : (written / size).clamp(0.0, 1.0));
            }
            return chunk;
          }),
        );
        await sink.flush();
      } finally {
        await sink.close();
      }
      if (_closing || !mounted) return;
      final player = Player(configuration: const PlayerConfiguration(title: 'Island', protocolWhitelist: ['file', 'crypto', 'data']));
      _player = player;
      _errors = player.stream.error.listen((error) {
        if (mounted && !_closing) setState(() => _error = '视频无法解码，请另存后用系统播放器打开。');
      });
      final controller = VideoController(player);
      setState(() => _controller = controller);
      await player.open(Media(file.uri.toString()));
    } catch (_) {
      if (mounted && !_closing) setState(() => _error = '无法播放视频，请确认附件已接收完成且有足够的临时空间。');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) unawaited(_player?.pause());
  }

  Future<void> _release() async {
    await _loading;
    await _errors?.cancel();
    await _player?.dispose();
    final folder = _temporary;
    if (folder != null && await folder.exists()) await folder.delete(recursive: true);
  }

  @override
  void dispose() {
    _closing = true;
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_release().catchError((Object _) {}));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Dialog.fullscreen(
    backgroundColor: const Color(0xff111816),
    child: CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): () => Navigator.pop(context)},
      child: Focus(
        autofocus: true,
        child: SafeArea(
          child: Column(
            children: [
              Row(
                children: [
                  IconButton(
                    tooltip: '关闭视频',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close, color: Colors.white),
                  ),
                  Expanded(
                    child: Text(
                      widget.item['name'] as String,
                      style: const TextStyle(color: Colors.white),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
              Expanded(
                child: _error != null
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Text(_error!, style: const TextStyle(color: Colors.white)),
                        ),
                      )
                    : _controller == null
                    ? Center(
                        child: SizedBox(
                          width: 240,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              LinearProgressIndicator(value: _progress),
                              const SizedBox(height: 16),
                              const Text('正在准备播放…', style: TextStyle(color: Colors.white)),
                            ],
                          ),
                        ),
                      )
                    : Video(controller: _controller!, controls: AdaptiveVideoControls),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
