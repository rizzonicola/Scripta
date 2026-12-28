import 'package:material_ui/material_ui.dart';

import 'color_schemes.dart';

class AppTheme {
  static const String defaultFontFamily = 'Inter';
  static const String monospaceFontFamily = 'JetBrains Mono';

  /// Scala dei raggi condivisa: piccola per i controlli, media per card e
  /// campi, grande per menu e dialoghi.
  static const double radiusSmall = 8;
  static const double radiusMedium = 12;
  static const double radiusLarge = 16;

  static String get baseLightThemeId => AppThemePalettes.solarizedLight.id;
  static String get baseDarkThemeId => AppThemePalettes.darkTeal.id;

  /// Campi che restano "carta nuda" (editor e ricerca): il tema globale
  /// aggiunge fill e bordi per ogni stato, quindi vanno spenti tutti.
  static const InputDecoration bareInputDecoration = InputDecoration(
    contentPadding: EdgeInsets.zero,
    filled: false,
    border: InputBorder.none,
    enabledBorder: InputBorder.none,
    focusedBorder: InputBorder.none,
    disabledBorder: InputBorder.none,
    errorBorder: InputBorder.none,
    focusedErrorBorder: InputBorder.none,
  );

  static String _resolveFontFamily(String fontFamily) {
    return fontFamily.toLowerCase() == 'jetbrains mono'
        ? monospaceFontFamily
        : defaultFontFamily;
  }

  static TextStyle getTextStyleForFont(
    String fontFamily, {
    double? fontSize,
    FontWeight? fontWeight,
    Color? color,
    double? height,
  }) {
    return TextStyle(
      fontFamily: _resolveFontFamily(fontFamily),
      fontSize: fontSize,
      fontWeight: fontWeight,
      color: color,
      height: height,
    );
  }

  static PopupMenuThemeData popupMenuTheme(AppThemePalette palette) {
    return PopupMenuThemeData(
      color: palette.brightness == Brightness.dark
          ? palette.surfaceElevated
          : palette.surface,
      elevation: 12,
      shadowColor: Colors.black.withValues(
        alpha: palette.brightness == Brightness.dark ? 0.32 : 0.12,
      ),
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(radiusLarge),
        side: BorderSide(color: palette.border.withValues(alpha: 0.85)),
      ),
      menuPadding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
      textStyle: TextStyle(fontSize: 13, color: palette.textPrimary),
      labelTextStyle: WidgetStateProperty.resolveWith((states) {
        final disabled = states.contains(WidgetState.disabled);
        return TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w500,
          color: disabled ? palette.textMuted : palette.textPrimary,
        );
      }),
      iconColor: palette.textSecondary,
      iconSize: 18,
      position: PopupMenuPosition.under,
      enableFeedback: true,
    );
  }

  static ThemeData fromPalette(
    AppThemePalette palette, {
    String fontFamily = 'Inter',
    bool applyFontGlobally = true,
  }) {
    final isDark = palette.brightness == Brightness.dark;
    final baseTheme = isDark ? ThemeData.dark() : ThemeData.light();
    final appliedTextTheme = baseTheme.textTheme.apply(
      fontFamily: applyFontGlobally
          ? _resolveFontFamily(fontFamily)
          : defaultFontFamily,
      bodyColor: palette.textPrimary,
      displayColor: palette.textPrimary,
    );
    final textTheme = appliedTextTheme.copyWith(
      headlineSmall: appliedTextTheme.headlineSmall?.copyWith(
        fontSize: 24,
        height: 1.25,
        fontWeight: FontWeight.w600,
        letterSpacing: -0.4,
        color: palette.textPrimary,
      ),
      titleLarge: appliedTextTheme.titleLarge?.copyWith(
        fontSize: 18,
        height: 1.3,
        fontWeight: FontWeight.w600,
        letterSpacing: -0.2,
        color: palette.textPrimary,
      ),
      titleMedium: appliedTextTheme.titleMedium?.copyWith(
        fontSize: 15,
        height: 1.35,
        fontWeight: FontWeight.w600,
        letterSpacing: -0.1,
        color: palette.textPrimary,
      ),
      titleSmall: appliedTextTheme.titleSmall?.copyWith(
        fontSize: 14,
        height: 1.35,
        fontWeight: FontWeight.w600,
        color: palette.textPrimary,
      ),
      bodyLarge: appliedTextTheme.bodyLarge?.copyWith(
        fontSize: 15,
        height: 1.5,
        color: palette.textPrimary,
      ),
      bodyMedium: appliedTextTheme.bodyMedium?.copyWith(
        fontSize: 14,
        height: 1.45,
        color: palette.textPrimary,
      ),
      bodySmall: appliedTextTheme.bodySmall?.copyWith(
        fontSize: 12.5,
        height: 1.45,
        color: palette.textSecondary,
      ),
      labelLarge: appliedTextTheme.labelLarge?.copyWith(
        fontSize: 13,
        fontWeight: FontWeight.w600,
        color: palette.textPrimary,
      ),
      labelMedium: appliedTextTheme.labelMedium?.copyWith(
        fontSize: 11.5,
        fontWeight: FontWeight.w600,
        letterSpacing: 0.2,
        color: palette.textSecondary,
      ),
      labelSmall: appliedTextTheme.labelSmall?.copyWith(
        fontSize: 11,
        fontWeight: FontWeight.w500,
        letterSpacing: 0.3,
        color: palette.textSecondary,
      ),
    );

    const onAccent = Color(0xFF0F172A);
    // Testo/icona sopra `primary`: scuro sulle palette con primario luminoso,
    // bianco quando il primario è scuro (Warm Paper dopo UX-06: bianco
    // 6.20:1, scuro 2.88:1). Soglia: luminanza sotto cui il bianco è AA.
    final onPrimary = palette.primary.computeLuminance() < 0.183
        ? Colors.white
        : onAccent;
    // Il testo sopra l'errore segue la luminanza del rosso, non il brightness
    // della palette, così il contrasto resta AA. ScriptaThemeExtension.dangerColor
    // legge da qui.
    final errorColor = isDark
        ? const Color(0xFFF87171)
        : const Color(0xFFB91C1C);
    final onErrorColor = isDark ? const Color(0xFF0F172A) : Colors.white;
    final primaryContainer = Color.alphaBlend(
      palette.primary.withValues(alpha: 0.16),
      palette.surface,
    );
    final secondaryContainer = Color.alphaBlend(
      palette.primary.withValues(alpha: 0.10),
      palette.surface,
    );

    final colorScheme =
        ColorScheme(
          brightness: palette.brightness,
          primary: palette.primary,
          onPrimary: onPrimary,
          secondary: palette.accent,
          onSecondary: onAccent,
          error: errorColor,
          onError: onErrorColor,
          surface: palette.surface,
          onSurface: palette.textPrimary,
          surfaceContainerHighest: palette.surfaceElevated,
          outline: palette.border,
          outlineVariant: palette.border.withValues(alpha: 0.6),
        ).copyWith(
          primaryContainer: primaryContainer,
          onPrimaryContainer: palette.primary,
          secondaryContainer: secondaryContainer,
          onSecondaryContainer: palette.primary,
          tertiary: palette.accent,
          onTertiary: onAccent,
          tertiaryContainer: Color.alphaBlend(
            palette.accent.withValues(alpha: 0.14),
            palette.surface,
          ),
          onTertiaryContainer: palette.accent,
          errorContainer: Color.alphaBlend(
            errorColor.withValues(alpha: 0.14),
            palette.surface,
          ),
          onErrorContainer: errorColor,
          surfaceDim: palette.background,
          surfaceBright: palette.surfaceElevated,
          surfaceContainerLowest: palette.background,
          surfaceContainerLow: palette.surface,
          surfaceContainer: palette.surface,
          surfaceContainerHigh: palette.surfaceElevated,
          onSurfaceVariant: palette.textSecondary,
          inverseSurface: palette.textPrimary,
          onInverseSurface: palette.background,
          inversePrimary: palette.primary,
          surfaceTint: Colors.transparent,
          shadow: Colors.black,
          scrim: Colors.black,
        );

    return ThemeData(
      useMaterial3: true,
      brightness: palette.brightness,
      scaffoldBackgroundColor: palette.background,
      canvasColor: palette.surface,
      hintColor: palette.textMuted,
      disabledColor: palette.textMuted.withValues(alpha: 0.6),
      colorScheme: colorScheme,
      textTheme: textTheme,
      cardTheme: CardThemeData(
        color: palette.surface,
        elevation: 0,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusMedium),
          side: BorderSide(color: palette.border, width: 1),
        ),
      ),
      dividerTheme: DividerThemeData(
        color: palette.border.withValues(alpha: 0.6),
        thickness: 1,
        space: 1,
      ),
      // La barra è parte della tela, non una fascia a sé: stesso colore del
      // contenuto e nessuna linea di separazione (la gerarchia la fanno i
      // controlli, non i contorni).
      appBarTheme: AppBarTheme(
        backgroundColor: palette.background,
        foregroundColor: palette.textPrimary,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        centerTitle: false,
        scrolledUnderElevation: 0,
        titleTextStyle: textTheme.titleMedium?.copyWith(
          fontSize: 17,
          fontWeight: FontWeight.w600,
        ),
        iconTheme: IconThemeData(color: palette.textPrimary, size: 20),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: palette.surfaceElevated,
        elevation: 16,
        shadowColor: Colors.black.withValues(alpha: isDark ? 0.4 : 0.16),
        surfaceTintColor: Colors.transparent,
        insetPadding: const EdgeInsets.all(24),
        titleTextStyle: textTheme.titleLarge?.copyWith(
          fontWeight: FontWeight.w600,
        ),
        contentTextStyle: textTheme.bodyMedium?.copyWith(height: 1.5),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusLarge),
          side: BorderSide(color: palette.border, width: 1),
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: palette.surfaceElevated,
        modalBackgroundColor: palette.surfaceElevated,
        surfaceTintColor: Colors.transparent,
        elevation: 12,
        modalElevation: 12,
        dragHandleColor: palette.textMuted,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: const BorderRadius.vertical(
            top: Radius.circular(radiusLarge),
          ),
          side: BorderSide(color: palette.border, width: 1),
        ),
      ),
      popupMenuTheme: popupMenuTheme(palette),
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: palette.surfaceElevated,
          borderRadius: BorderRadius.circular(radiusSmall),
          border: Border.all(color: palette.border),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        textStyle: textTheme.bodySmall?.copyWith(
          color: palette.textPrimary,
          fontSize: 12,
        ),
        waitDuration: const Duration(milliseconds: 400),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: _buttonStyle(palette, textTheme),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: _buttonStyle(palette, textTheme).copyWith(
          side: WidgetStatePropertyAll(
            BorderSide(color: palette.border.withValues(alpha: 0.85)),
          ),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: _buttonStyle(palette, textTheme).copyWith(
          minimumSize: const WidgetStatePropertyAll(Size(44, 44)),
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          ),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(radiusSmall),
            ),
          ),
        ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: ButtonStyle(
          overlayColor: WidgetStatePropertyAll(
            palette.primary.withValues(alpha: 0.08),
          ),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(radiusSmall),
            ),
          ),
        ),
      ),
      inputDecorationTheme: InputDecorationThemeData(
        filled: true,
        fillColor: palette.surfaceElevated,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 12,
        ),
        hintStyle: textTheme.bodyMedium?.copyWith(color: palette.textMuted),
        labelStyle: textTheme.bodyMedium?.copyWith(
          color: palette.textSecondary,
        ),
        floatingLabelStyle: textTheme.labelMedium?.copyWith(
          color: palette.primary,
        ),
        prefixIconColor: palette.textSecondary,
        suffixIconColor: palette.textSecondary,
        border: _inputBorder(palette.border.withValues(alpha: 0.35)),
        enabledBorder: _inputBorder(palette.border.withValues(alpha: 0.35)),
        disabledBorder: _inputBorder(palette.border.withValues(alpha: 0.2)),
        focusedBorder: _inputBorder(palette.primary, width: 1.5),
        errorBorder: _inputBorder(errorColor),
        focusedErrorBorder: _inputBorder(errorColor, width: 1.5),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return onPrimary;
          }
          return palette.textMuted;
        }),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return palette.primary;
          }
          return palette.border.withValues(alpha: 0.5);
        }),
        trackOutlineColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return Colors.transparent;
          }
          return palette.border;
        }),
        overlayColor: WidgetStatePropertyAll(
          palette.primary.withValues(alpha: 0.08),
        ),
      ),
      radioTheme: RadioThemeData(
        fillColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return palette.primary;
          }
          return palette.textMuted;
        }),
        overlayColor: WidgetStatePropertyAll(
          palette.primary.withValues(alpha: 0.08),
        ),
      ),
      checkboxTheme: CheckboxThemeData(
        fillColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return palette.primary;
          }
          return Colors.transparent;
        }),
        checkColor: WidgetStatePropertyAll(onPrimary),
        side: BorderSide(color: palette.border, width: 1.5),
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(4)),
        ),
        overlayColor: WidgetStatePropertyAll(
          palette.primary.withValues(alpha: 0.08),
        ),
      ),
      sliderTheme: SliderThemeData(
        trackHeight: 3,
        activeTrackColor: palette.primary,
        inactiveTrackColor: palette.border.withValues(alpha: 0.55),
        thumbColor: palette.primary,
        overlayColor: palette.primary.withValues(alpha: 0.12),
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 8),
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 16),
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: palette.primary,
        linearTrackColor: palette.border.withValues(alpha: 0.4),
        circularTrackColor: Colors.transparent,
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: palette.surfaceElevated,
        contentTextStyle: textTheme.bodyMedium?.copyWith(
          color: palette.textPrimary,
        ),
        actionTextColor: palette.primary,
        elevation: 8,
        insetPadding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusMedium),
          side: BorderSide(color: palette.border),
        ),
      ),
      listTileTheme: ListTileThemeData(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusSmall),
        ),
        contentPadding: const EdgeInsets.symmetric(horizontal: 16),
        minVerticalPadding: 8,
        iconColor: palette.textSecondary,
        textColor: palette.textPrimary,
        selectedColor: palette.primary,
        selectedTileColor: palette.primary.withValues(alpha: 0.08),
        titleTextStyle: textTheme.bodyMedium?.copyWith(
          fontWeight: FontWeight.w500,
        ),
        subtitleTextStyle: textTheme.bodySmall?.copyWith(
          color: palette.textSecondary,
        ),
      ),
      drawerTheme: DrawerThemeData(
        // Anche le zone sotto le barre di sistema sono tela, non una fascia
        // di superficie diversa dal contenuto del drawer.
        backgroundColor: palette.background,
        surfaceTintColor: Colors.transparent,
        scrimColor: Colors.black.withValues(alpha: 0.45),
      ),
      scrollbarTheme: ScrollbarThemeData(
        thickness: const WidgetStatePropertyAll(6),
        radius: const Radius.circular(3),
        thumbColor: WidgetStatePropertyAll(
          palette.border.withValues(alpha: 0.8),
        ),
        trackColor: WidgetStatePropertyAll(
          palette.surface.withValues(alpha: 0.4),
        ),
      ),
      textSelectionTheme: TextSelectionThemeData(
        cursorColor: palette.primary,
        selectionColor: palette.primary.withValues(alpha: 0.28),
        selectionHandleColor: palette.primary,
      ),
    );
  }

  static ButtonStyle _buttonStyle(
    AppThemePalette palette,
    TextTheme textTheme,
  ) {
    return ButtonStyle(
      minimumSize: const WidgetStatePropertyAll(Size(48, 44)),
      padding: const WidgetStatePropertyAll(
        EdgeInsets.symmetric(horizontal: 18, vertical: 10),
      ),
      shape: WidgetStatePropertyAll(
        RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusSmall),
        ),
      ),
      textStyle: WidgetStatePropertyAll(
        textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600),
      ),
      overlayColor: WidgetStatePropertyAll(
        palette.primary.withValues(alpha: 0.08),
      ),
    );
  }

  static InputBorder _inputBorder(Color color, {double width = 1}) {
    return OutlineInputBorder(
      borderRadius: BorderRadius.circular(radiusMedium),
      borderSide: BorderSide(color: color, width: width),
    );
  }

  /// Coppia chiaro/scuro da costruire per [themeMode].
  ///
  /// Sistema usa i due temi base (Warm Paper di giorno, Scripta Dark Teal di
  /// notte), non la palette scelta: così la modalità Tema ha un effetto
  /// reale. Le altre modalità usano la palette selezionata; per una palette
  /// custom la luminosità è quella della palette stessa.
  static ({String light, String dark}) themeIdsFor({
    required ThemeMode themeMode,
    required String selectedThemeId,
  }) {
    if (themeMode == ThemeMode.system) {
      return (light: baseLightThemeId, dark: baseDarkThemeId);
    }
    return (light: selectedThemeId, dark: selectedThemeId);
  }

  /// Modalità da mostrare selezionata nella sezione Tema.
  ///
  /// `null` = palette fuori dalla coppia base: nessun indicatore nella
  /// sezione Tema, la selezione resta solo nella Palette Colori.
  static ThemeMode? baseThemeModeFor({
    required ThemeMode themeMode,
    required String selectedThemeId,
  }) {
    if (themeMode == ThemeMode.system) return ThemeMode.system;
    if (selectedThemeId == baseLightThemeId) {
      return ThemeMode.light;
    }
    if (selectedThemeId == baseDarkThemeId) {
      return ThemeMode.dark;
    }
    return null;
  }

  static ThemeData lightTheme({
    String? themeId,
    String fontFamily = 'Inter',
    bool applyFontGlobally = true,
  }) {
    final palette = AppThemePalettes.getById(
      themeId,
      fallbackBrightness: Brightness.light,
    );
    return fromPalette(
      palette,
      fontFamily: fontFamily,
      applyFontGlobally: applyFontGlobally,
    );
  }

  static ThemeData darkTheme({
    String? themeId,
    String fontFamily = 'Inter',
    bool applyFontGlobally = true,
  }) {
    final palette = AppThemePalettes.getById(
      themeId,
      fallbackBrightness: Brightness.dark,
    );
    return fromPalette(
      palette,
      fontFamily: fontFamily,
      applyFontGlobally: applyFontGlobally,
    );
  }
}
