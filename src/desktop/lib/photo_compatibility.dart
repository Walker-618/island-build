import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;

const maxHeifInputBytes = 32 * 1024 * 1024;
const _photos = MethodChannel('lanchat/photos');

bool heifName(String name) => RegExp(r'\.hei[cf]$', caseSensitive: false).hasMatch(name);

bool isHeifPhoto(String name, Uint8List bytes) {
  if (heifName(name)) return true;
  if (bytes.length < 16 || String.fromCharCodes(bytes.sublist(4, 8)) != 'ftyp') return false;
  final end = ByteData.sublistView(bytes).getUint32(0).clamp(0, bytes.length < 128 ? bytes.length : 128);
  const heifBrands = {'heic', 'heix', 'hevc', 'hevx', 'heim', 'heis', 'hevm', 'hevs', 'mif1', 'msf1'};
  final brands = {
    for (var offset = 8; offset + 4 <= end; offset += 4)
      if (offset != 12) String.fromCharCodes(bytes.sublist(offset, offset + 4)),
  };
  return !brands.contains('avif') && !brands.contains('avis') && brands.any(heifBrands.contains);
}

bool attachmentIsHeif(Map<String, dynamic> item) {
  final encoded = item['bytes'];
  if (encoded is! String) return false;
  final header = base64Decode(encoded.length > 172 ? encoded.substring(0, 172) : encoded);
  return isHeifPhoto(item['name'] as String, header);
}

Future<({String name, Uint8List bytes})> heifToJpeg(String name, Uint8List bytes) async {
  final jpeg = bytes.length >= 3 && bytes[0] == 0xff && bytes[1] == 0xd8 && bytes[2] == 0xff
      ? bytes
      : await _photos.invokeMethod<Uint8List>('toJpeg', bytes);
  if (jpeg == null || jpeg.length < 3 || jpeg[0] != 0xff || jpeg[1] != 0xd8 || jpeg[2] != 0xff) {
    throw const FormatException('Could not convert photo to JPEG');
  }
  return (name: '${path.basenameWithoutExtension(name)}.jpg', bytes: jpeg);
}
