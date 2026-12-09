import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:scripta/core/theme/app_theme.dart';
import 'package:scripta/core/theme/color_schemes.dart';

void main() {
  group('Tema e palette', () {
    test('Sistema costruisce la coppia base, non la palette custom', () {
      final ids = AppTheme.themeIdsFor(
        themeMode: ThemeMode.system,
        selectedThemeId: AppThemePalettes.nord.id,
      );
      expect(ids.light, AppThemePalettes.solarizedLight.id);
      expect(ids.dark, AppThemePalettes.darkTeal.id);
    });

    test('Warm Paper e Dark Teal accendono Chiaro e Scuro', () {
      expect(
        AppTheme.baseThemeModeFor(
          themeMode: ThemeMode.light,
          selectedThemeId: AppThemePalettes.solarizedLight.id,
        ),
        ThemeMode.light,
      );
      expect(
        AppTheme.baseThemeModeFor(
          themeMode: ThemeMode.dark,
          selectedThemeId: AppThemePalettes.darkTeal.id,
        ),
        ThemeMode.dark,
      );
    });

    test('Una palette custom non accende la sezione Tema', () {
      expect(
        AppTheme.baseThemeModeFor(
          themeMode: ThemeMode.dark,
          selectedThemeId: AppThemePalettes.nord.id,
        ),
        isNull,
      );
      expect(
        AppTheme.baseThemeModeFor(
          themeMode: ThemeMode.light,
          selectedThemeId: AppThemePalettes.cleanLight.id,
        ),
        isNull,
      );
    });

    test('Sistema resta selezionato anche con una palette custom', () {
      expect(
        AppTheme.baseThemeModeFor(
          themeMode: ThemeMode.system,
          selectedThemeId: AppThemePalettes.nord.id,
        ),
        ThemeMode.system,
      );
    });

    test('Fuori da Sistema la palette scelta vale per entrambi i temi', () {
      final ids = AppTheme.themeIdsFor(
        themeMode: ThemeMode.dark,
        selectedThemeId: AppThemePalettes.nord.id,
      );
      expect(ids.light, AppThemePalettes.nord.id);
      expect(ids.dark, AppThemePalettes.nord.id);
    });
  });
}
