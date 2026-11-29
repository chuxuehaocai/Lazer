import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/data/models.dart';
import 'package:lazer_nextgen/theme/apple_design.dart';
import 'package:lazer_nextgen/theme/shape_scale.dart';
import 'package:lazer_nextgen/ui/playlist_page.dart';

const _playlist = Playlist(
  id: 'corner-playlist',
  name: 'Corner playlist',
  trackIds: <String>[],
  coverSeed: 1,
  trackCount: 3,
);

Future<void> _mount(WidgetTester tester, double cornerPx) async {
  await tester.pumpWidget(
    MaterialApp(
      showSemanticsDebugger: false,
      theme: buildAppleTheme(),
      home: AppleShape(
        scale: AppleShape.scaleOfPx(cornerPx),
        cardPx: cornerPx,
        manual: true,
        child: AppPlaylistHeader(
          playlist: _playlist,
          compact: false,
          onPlay: () {},
          onDownload: () {},
          onShuffle: () {},
        ),
      ),
    ),
  );
  await tester.pump();
}

BorderRadius _shapeRadius(OutlinedBorder shape) {
  expect(shape, isA<RoundedRectangleBorder>());
  return (shape as RoundedRectangleBorder).borderRadius.resolve(TextDirection.ltr);
}

void main() {
  for (final double cornerPx in <double>[0, 20]) {
    testWidgets(
      'playlist header controls follow the corner scale at $cornerPx px',
      (tester) async {
        await _mount(tester, cornerPx);
        final expected = cornerPx / AppleShape.basePx * 12;
        final filled = tester.widget<FilledButton>(find.byType(FilledButton));
        final outlined = tester.widget<OutlinedButton>(
          find.byType(OutlinedButton),
        );
        final icon = tester.widget<IconButton>(
          find.byKey(const ValueKey<String>('playlist-shuffle')),
        );
        for (final shape in [
          filled.style!.shape!.resolve(<WidgetState>{})!,
          outlined.style!.shape!.resolve(<WidgetState>{})!,
          icon.style!.shape!.resolve(<WidgetState>{})!,
        ]) {
          expect(
            _shapeRadius(shape).topLeft.x,
            closeTo(expected, .01),
          );
        }
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }
}
