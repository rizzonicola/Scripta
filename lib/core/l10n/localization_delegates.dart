import 'package:flutter/widgets.dart' show LocalizationsDelegate;
import 'package:material_ui/material_ui.dart' show GlobalMaterialLocalizations;

import 'app_localizations.dart';

/// Delegate di localizzazione dell'app (Flutter 3.50 + material_ui).
///
/// `AppLocalizations.localizationsDelegates` (generato da `gen-l10n`) usa
/// ancora i delegate deprecati di `flutter_localizations`: darebbe stringhe
/// Material in inglese nelle altre lingue. Qui si compone la lista corretta:
/// `GlobalMaterialLocalizations.delegates` include già Widgets e Cupertino.
/// Quando Flutter correggerà gen-l10n (flutter/flutter#191072) basterà
/// tornare a `AppLocalizations.localizationsDelegates` cambiando SOLO questo file.
const List<LocalizationsDelegate<dynamic>> kAppLocalizationsDelegates = [
  AppLocalizations.delegate,
  ...GlobalMaterialLocalizations.delegates,
];
