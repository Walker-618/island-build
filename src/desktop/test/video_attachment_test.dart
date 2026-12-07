import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lanchat/message_content.dart';

void main() {
  test('video detection keeps a selected movie out of image albums', () {
    for (final name in ['video.mp4', 'IMG_1000.MOV', 'clip.mkv', 'movie.m4v']) {
      final item = {'name': name, 'isImage': false};
      expect(attachmentIsVideo(item), isTrue);
      expect(attachmentIsImage(item), isFalse);
    }
    expect(
      messageSummary({
        'kind': 'bundle',
        'items': [
          {'name': 'clip.mov', 'size': 3},
        ],
      }),
      contains('[视频]'),
    );
  });

  testWidgets('video messages have a play entry and attachment menus work with mouse and touch', (tester) async {
    Map<String, dynamic>? selected;
    final item = <String, dynamic>{'kind': 'file', 'id': 'v', 'name': 'clip.mov', 'size': 3, 'bytes': 'AQID', 'isImage': false};
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              width: 290,
              child: MessageContent(
                message: item,
                onExport: (_) async {},
                onAttachmentMenu: (file, position) async {
                  selected = file;
                },
              ),
            ),
          ),
        ),
      ),
    );
    expect(find.byIcon(Icons.play_circle_fill_rounded), findsOneWidget);
    expect(find.textContaining('点击播放'), findsOneWidget);
    expect(find.byKey(const ValueKey('album-v')), findsNothing);
    final tile = find.byKey(const ValueKey('attachment-v-clip.mov'));
    await tester.tap(tile, buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(selected, item);
    selected = null;
    await tester.longPress(tile);
    await tester.pumpAndSettle();
    expect(selected, item);
    expect(tester.takeException(), isNull);
  });
}
