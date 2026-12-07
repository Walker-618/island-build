import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:lanchat_sync_core/lanchat_sync_core.dart';

import 'local_settings.dart';

String attachmentFileId(Map<String, dynamic> item) {
  final ref = AttachmentRef.fromItem(item);
  return ref?.id ?? sha256.convert(utf8.encode('${item['name']}/${item['bytes']}')).toString();
}

Stream<List<int>> attachmentBytes(Map<String, dynamic> item, DeviceSession? session) {
  final ref = AttachmentRef.fromItem(item);
  if (ref == null) return Stream.value(base64Decode(item['bytes'] as String));
  if (session == null || !session.attachments.has(ref)) throw StateError('附件尚未接收完成');
  return session.attachments.open(ref);
}

Future<File> savedAttachment(Map<String, dynamic> item, DeviceSession? session, LocalSettings settings) async =>
    File(await settings.autoSaveAttachment(attachmentFileId(item), item['name'] as String, attachmentBytes(item, session)));
