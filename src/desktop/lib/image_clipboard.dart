import 'dart:convert';
import 'dart:ui' as ui;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:lanchat_sync_core/lanchat_sync_core.dart';
import 'package:pasteboard/pasteboard.dart';

Future<Uint8List> imageAsPng(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  try {
    final frame = await codec.getNextFrame();
    try {
      final png = await frame.image.toByteData(format: ui.ImageByteFormat.png);
      if (png == null) throw StateError('Image conversion failed');
      return png.buffer.asUint8List();
    } finally {
      frame.image.dispose();
    }
  } finally {
    codec.dispose();
  }
}

Future<void> copyAttachmentImage(BuildContext context, Map<String, dynamic> image, DeviceSession? session) async {
  try {
    final ref = AttachmentRef.fromItem(image);
    Uint8List bytes;
    if (ref == null) {
      bytes = base64Decode(image['bytes'] as String);
    } else {
      if (session == null || !session.attachments.has(ref)) throw StateError('Image not available');
      final buffer = BytesBuilder(copy: false);
      await for (final chunk in session.attachments.open(ref)) {
        buffer.add(chunk);
      }
      bytes = buffer.takeBytes();
    }
    await Pasteboard.writeImage(await imageAsPng(bytes));
    if (context.mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('图片已复制')));
  } catch (_) {
    if (context.mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('图片复制失败，请确认已接收完成且格式可预览。')));
  }
}
