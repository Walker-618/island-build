import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lanchat_sync_core/lanchat_sync_core.dart';

import 'attachment_image.dart';
import 'photo_compatibility.dart';
import 'image_clipboard.dart';

/// Full-screen album viewer. Images remain one message in the chat timeline.
Future<void> showImageGallery(BuildContext context, List<Map<String, dynamic>> images, int initialIndex, {DeviceSession? session}) =>
    showDialog<void>(
      context: context,
      useSafeArea: false,
      builder: (_) => _ImageGallery(images: images, initialIndex: initialIndex, session: session),
    );

class _ImageGallery extends StatefulWidget {
  final List<Map<String, dynamic>> images;
  final int initialIndex;
  final DeviceSession? session;
  const _ImageGallery({required this.images, required this.initialIndex, this.session});
  @override
  State<_ImageGallery> createState() => _ImageGalleryState();
}

class _ImageGalleryState extends State<_ImageGallery> {
  late final PageController _pages = PageController(initialPage: widget.initialIndex);
  late int _index = widget.initialIndex;
  bool _zoomed = false;
  Future<void> _move(int delta) async {
    final next = (_index + delta).clamp(0, widget.images.length - 1);
    await _pages.animateToPage(next, duration: const Duration(milliseconds: 180), curve: Curves.easeOut);
  }

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Dialog.fullscreen(
    backgroundColor: const Color(0xff111816),
    child: Shortcuts(
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.arrowLeft): _PreviousImage(),
        SingleActivator(LogicalKeyboardKey.arrowRight): _NextImage(),
        SingleActivator(LogicalKeyboardKey.escape): DismissIntent(),
      },
      child: Actions(
        actions: {
          _PreviousImage: CallbackAction<_PreviousImage>(
            onInvoke: (_) {
              _move(-1);
              return null;
            },
          ),
          _NextImage: CallbackAction<_NextImage>(
            onInvoke: (_) {
              _move(1);
              return null;
            },
          ),
          DismissIntent: CallbackAction<DismissIntent>(
            onInvoke: (_) {
              Navigator.pop(context);
              return null;
            },
          ),
        },
        child: Focus(
          autofocus: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => Navigator.pop(context),
            child: SafeArea(
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
                    child: Row(
                      children: [
                        IconButton(
                          tooltip: '关闭图片',
                          onPressed: () => Navigator.pop(context),
                          icon: const Icon(Icons.close_rounded, color: Colors.white),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            widget.images[_index]['name'] as String,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: Colors.white, fontSize: 13),
                          ),
                        ),
                        Text(
                          '${_index + 1} / ${widget.images.length}',
                          key: const ValueKey('gallery-counter'),
                          style: const TextStyle(color: Colors.white70, fontSize: 13),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: Stack(
                      children: [
                        PageView.builder(
                          key: const ValueKey('gallery-pages'),
                          controller: _pages,
                          physics: _zoomed ? const NeverScrollableScrollPhysics() : null,
                          itemCount: widget.images.length,
                          onPageChanged: (index) => setState(() {
                            _index = index;
                            _zoomed = false;
                          }),
                          itemBuilder: (_, index) => _ZoomableImage(
                            key: ValueKey('gallery-image-$index'),
                            image: widget.images[index],
                            session: widget.session,
                            onZoom: (zoomed) {
                              if (index == _index && mounted && zoomed != _zoomed) setState(() => _zoomed = zoomed);
                            },
                          ),
                        ),
                        if (_index > 0)
                          Positioned(
                            left: 8,
                            top: 0,
                            bottom: 0,
                            child: Center(
                              child: IconButton.filledTonal(tooltip: '上一张', onPressed: () => _move(-1), icon: const Icon(Icons.chevron_left_rounded)),
                            ),
                          ),
                        if (_index < widget.images.length - 1)
                          Positioned(
                            right: 8,
                            top: 0,
                            bottom: 0,
                            child: Center(
                              child: IconButton.filledTonal(tooltip: '下一张', onPressed: () => _move(1), icon: const Icon(Icons.chevron_right_rounded)),
                            ),
                          ),
                      ],
                    ),
                  ),
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 18),
                    child: Text('左右滑动切换 · 双击或手势缩放', style: TextStyle(color: Colors.white54, fontSize: 12)),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

class _PreviousImage extends Intent {
  const _PreviousImage();
}

class _NextImage extends Intent {
  const _NextImage();
}

class _ZoomableImage extends StatefulWidget {
  final Map<String, dynamic> image;
  final ValueChanged<bool> onZoom;
  final DeviceSession? session;
  const _ZoomableImage({required this.image, required this.onZoom, this.session, super.key});
  @override
  State<_ZoomableImage> createState() => _ZoomableImageState();
}

class _ZoomableImageState extends State<_ZoomableImage> {
  final _transform = TransformationController();
  Offset _tap = Offset.zero;
  @override
  void dispose() {
    _transform.dispose();
    super.dispose();
  }

  void _doubleTap() {
    final zoomed = _transform.value.getMaxScaleOnAxis() > 1.01;
    _transform.value = zoomed ? Matrix4.identity() : (Matrix4.diagonal3Values(2.5, 2.5, 1)..setTranslationRaw(-_tap.dx * 1.5, -_tap.dy * 1.5, 0));
    widget.onZoom(!zoomed);
  }

  @override
  Widget build(BuildContext context) => InteractiveViewer(
    transformationController: _transform,
    minScale: 1,
    maxScale: 5,
    trackpadScrollCausesScale: true,
    onInteractionEnd: (_) => widget.onZoom(_transform.value.getMaxScaleOnAxis() > 1.01),
    child: SizedBox.expand(
      child: Center(
        child: GestureDetector(
          // An image tap stays in the viewer. Background taps bubble to the
          // outer gesture handler, including the margins around a small image.
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          onTap: () {},
          onSecondaryTapUp: (details) async {
            final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
            final action = await showMenu<String>(
              context: context,
              position: RelativeRect.fromRect(details.globalPosition & const Size(1, 1), Offset.zero & overlay.size),
              items: const [PopupMenuItem(value: 'copy', child: Text('复制图片'))],
            );
            if (action == 'copy' && context.mounted) await copyAttachmentImage(context, widget.image, widget.session);
          },
          onLongPress: () => copyAttachmentImage(context, widget.image, widget.session),
          onDoubleTapDown: (details) {
            final viewport = context.findRenderObject()! as RenderBox;
            _tap = viewport.globalToLocal(details.globalPosition);
          },
          onDoubleTap: _doubleTap,
          child: attachmentPreview(
            item: widget.image,
            session: widget.session,
            fit: BoxFit.contain,
            errorBuilder: (_, error, stack) => Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                attachmentIsHeif(widget.image) ? '这张 HEIC 照片可在 iPhone 上用新版重新发送为 JPG。' : '此图片格式暂不支持预览',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}
