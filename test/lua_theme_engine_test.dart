import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lazer_nextgen/plugins/lua_theme_engine.dart';

void main() {
  test('decodes bounded Lua theme and layout tokens', () {
    final bundle = LuaThemeEngine.decode({
      'theme': {
        'id': 'lua.demo',
        'name': 'Demo',
        'elements': {
          'displayWeight': 850,
          'groupedCardRadius': 18,
          'glassBlurSigma': 1000,
          'lyricSpringStiffnessScale': 1.4,
          'lyricStaggerDelay': .08,
          'lyricFocusScaleDelta': 5,
        },
      },
      'layout': {
        'id': 'lua.compact',
        'name': 'Compact',
        'compactInset': 20,
        'maxContentWidth': 980,
      },
    });
    expect(bundle, isNotNull);
    expect(bundle!.theme!.id, 'lua.demo');
    expect(bundle.theme!.displayWeight, 850);
    expect(bundle.theme!.displayFontWeight, FontWeight.w800);
    expect(bundle.theme!.glassBlurSigma, 48);
    expect(bundle.theme!.lyricSpringStiffnessScale, 1.4);
    expect(bundle.theme!.lyricStaggerDelay, .08);
    expect(bundle.theme!.lyricFocusScaleDelta, 5);
    expect(bundle.layout!.id, 'lua.compact');
    expect(bundle.layout!.maxContentWidth, 980);
  });

  test('freshly decoded unchanged skin compares by value', () {
    final response = {
      'theme': {
        'id': 'lua.demo',
        'name': 'Demo',
        'elements': {'groupedCardRadius': 18},
      },
      'layout': {'id': 'lua.compact', 'name': 'Compact'},
    };
    final first = LuaThemeEngine.decode(response);
    final second = LuaThemeEngine.decode(response);
    expect(first, isNotNull);
    expect(second, isNotNull);
    expect(second!.theme, first!.theme);
    expect(second.layout, first.layout);
  });

  test(
    'optional UI fields preserve legacy defaults and survive skin snapshots',
    () {
      final legacy = LuaThemeEngine.decode({'theme': {}})!.theme!;
      expect(legacy.cutShape, isNull);
      expect(legacy.actionFillFor(Brightness.light), isNull);
      expect(legacy.headingLabels, isEmpty);
      expect(legacy.springControls, isTrue);

      final skin = LuaThemeEngine.decode({
        'theme': {
          'elements': {
            'controlCut': 99,
            'springControls': false,
            'emptyStateHatch': true,
            'trackDividers': true,
            'headingLabels': {'library': '// LIBRARY', 'bad': 5},
            'colors': {'actionFill': '#fffa00'},
            'darkColors': {'actionFill': '#b8ff3d'},
          },
        },
        'layout': {'showLibraryCounts': true},
      })!;
      final theme = skin.theme!;
      expect(theme.controlCut, 16);
      expect(theme.cutShape, isA<BeveledRectangleBorder>());
      expect(theme.headingLabels, {'library': '// LIBRARY'});
      expect(theme.actionFillFor(Brightness.dark), const Color(0xFFB8FF3D));
      final restored = LuaThemeEngine.decode({
        'theme': theme.toJson(),
        'layout': skin.layout!.toJson(),
      })!;
      expect(restored.theme, theme);
      expect(restored.layout, skin.layout);
      expect(restored.layout!.showLibraryCounts, isTrue);
    },
  );

  test('ignores malformed and empty skin responses', () {
    expect(LuaThemeEngine.decode(null), isNull);
    expect(LuaThemeEngine.decode({'theme': 'not-a-map'}), isNull);
    expect(
      LuaThemeEngine.decode({
        'theme': {'id': 'only-theme', 'elements': {}},
      })!.layout,
      isNull,
    );
  });
}
