import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lanchat/photo_compatibility.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('HEIF is recognized by contents and the converted data and extension are JPEG', () async {
    final heic = Uint8List.fromList([0, 0, 0, 20, ...'ftypheic'.codeUnits, 0, 0, 0, 0, ...'mif1'.codeUnits]);
    final avif = Uint8List.fromList([0, 0, 0, 20, ...'ftypavif'.codeUnits, 0, 0, 0, 0, ...'mif1'.codeUnits]);
    expect(isHeifPhoto('IMG_005.jpg', heic), isTrue);
    expect(isHeifPhoto('photo.avif', avif), isFalse);
    final jpeg = Uint8List.fromList([0xff, 0xd8, 0xff, 0xe0]);
    var conversions = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('lanchat/photos'), (call) async {
      conversions++;
      expect(call.method, 'toJpeg');
      expect(call.arguments, heic);
      return jpeg;
    });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('lanchat/photos'), null),
    );
    final converted = await heifToJpeg('IMG_005.HEIC', heic);
    expect(converted.name, 'IMG_005.jpg');
    expect(converted.bytes, jpeg);
    expect((await heifToJpeg('already-jpeg.heic', jpeg)).bytes, jpeg);
    expect(conversions, 1);
  });
}
