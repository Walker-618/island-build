import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:lanchat_sync_core/lanchat_sync_core.dart';

const _imagePlaceholder = Center(widthFactor: 1, heightFactor: 1, child: Icon(Icons.image_outlined));

Widget attachmentPreview({
  required Map<String, dynamic> item,
  required DeviceSession? session,
  required BoxFit fit,
  required ImageErrorWidgetBuilder errorBuilder,
  int? cacheWidth,
}) {
  final encoded = item['bytes'];
  if (encoded is String) return AttachmentImage(encoded: encoded, fit: fit, errorBuilder: errorBuilder, cacheWidth: cacheWidth);
  final ref = AttachmentRef.fromItem(item);
  if (ref == null || session == null) return _imagePlaceholder;
  return _StoredAttachmentImage(
    key: ValueKey((session, ref.id)),
    session: session,
    ref: ref,
    fit: fit,
    cacheWidth: cacheWidth,
    errorBuilder: errorBuilder,
  );
}

class _StoredAttachmentImage extends StatefulWidget {
  final DeviceSession session;
  final AttachmentRef ref;
  final BoxFit fit;
  final int? cacheWidth;
  final ImageErrorWidgetBuilder errorBuilder;
  const _StoredAttachmentImage({
    required this.session,
    required this.ref,
    required this.fit,
    required this.cacheWidth,
    required this.errorBuilder,
    super.key,
  });

  @override
  State<_StoredAttachmentImage> createState() => _StoredAttachmentImageState();
}

class _StoredAttachmentImageState extends State<_StoredAttachmentImage> {
  Future<Uint8List?>? _preview;

  @override
  Widget build(BuildContext context) => StreamBuilder<void>(
    stream: widget.session.attachmentChanges,
    builder: (context, _) {
      if (!widget.session.attachments.has(widget.ref)) return _imagePlaceholder;
      _preview ??= widget.session.attachments.preview(widget.ref);
      return FutureBuilder<Uint8List?>(
        future: _preview,
        builder: (context, snapshot) {
          if (snapshot.hasError) return widget.errorBuilder(context, snapshot.error!, snapshot.stackTrace);
          final bytes = snapshot.data;
          if (bytes == null) return _imagePlaceholder;
          return Image.memory(bytes, fit: widget.fit, cacheWidth: widget.cacheWidth, errorBuilder: widget.errorBuilder);
        },
      );
    },
  );
}

class AttachmentImage extends StatefulWidget {
  final String encoded;
  final BoxFit fit;
  final int? cacheWidth;
  final ImageErrorWidgetBuilder errorBuilder;

  const AttachmentImage({required this.encoded, required this.fit, required this.errorBuilder, this.cacheWidth, super.key});

  @override
  State<AttachmentImage> createState() => _AttachmentImageState();
}

class _AttachmentImageState extends State<AttachmentImage> {
  late MemoryImage _image = MemoryImage(base64Decode(widget.encoded));

  @override
  void didUpdateWidget(AttachmentImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.encoded != widget.encoded) {
      _image = MemoryImage(base64Decode(widget.encoded));
    }
  }

  @override
  Widget build(BuildContext context) =>
      Image(image: ResizeImage.resizeIfNeeded(widget.cacheWidth, null, _image), fit: widget.fit, errorBuilder: widget.errorBuilder);
}
