import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/constants/app_constants.dart';
import '../../../core/l10n/app_localizations.dart';
import '../../../core/l10n/attachment_strings.dart';
import '../../../core/l10n/desktop_strings.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/theme/color_schemes.dart';
import '../../../core/utils/app_commands.dart';
import '../../../core/utils/haptics_helper.dart';
import '../../../core/utils/platform_utils.dart';
import '../../../core/widgets/shortcuts_help_dialog.dart';
import '../../attachments/providers/attachment_prefs_provider.dart';
import '../providers/settings_provider.dart';
import 'about_credits_dialog.dart';
import 'account_sync_section.dart';
import 'settings_section_header.dart';

const Map<String, String> _fontFamilyLabels = {
  'Inter': 'Inter (Clean Modern Sans)',
  'JetBrains Mono': 'JetBrains Mono (Monospace)',
};

class SettingsView extends ConsumerWidget {
  const SettingsView({super.key});

  static Future<void> show(BuildContext context) {
    if (isDesktopPlatform) {
      final size = MediaQuery.sizeOf(context);
      return showDialog<void>(
        context: context,
        builder: (ctx) => Dialog(
          clipBehavior: Clip.antiAlias,
          child: SizedBox(
            width: (size.width - 48).clamp(320.0, 760.0).toDouble(),
            height: (size.height * 0.86).clamp(400.0, 900.0).toDouble(),
            child: const SettingsView(),
          ),
        ),
      );
    }
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) =>
          const FractionallySizedBox(heightFactor: 0.85, child: SettingsView()),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final settings = ref.watch(settingsProvider);
    final horizontalPadding = MediaQuery.sizeOf(context).width >= 700
        ? 40.0
        : 20.0;
    // In Sistema la palette attiva è quella base per la luminosità corrente;
    // con una palette custom è la palette scelta. Così la card selezionata
    // sotto non contraddice mai l'indicatore della sezione Tema.
    final themeIds = AppTheme.themeIdsFor(
      themeMode: settings.themeMode,
      selectedThemeId: settings.selectedThemeId,
    );
    final activeThemeId = theme.brightness == Brightness.dark
        ? themeIds.dark
        : themeIds.light;
    final selectedBaseMode = AppTheme.baseThemeModeFor(
      themeMode: settings.themeMode,
      selectedThemeId: settings.selectedThemeId,
    );

    return Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AppBar(
        // Stessa superficie del pannello, ma opaca: il contenuto che scorre
        // sotto non deve intravedersi dietro titolo e pulsante di chiusura.
        backgroundColor: theme.surfaceElevated,
        title: Text(l10n.settings),
        automaticallyImplyLeading: false,
        actions: [
          IconButton(
            icon: const Icon(Icons.close_rounded),
            onPressed: () => Navigator.of(context).pop(),
          ),
        ],
      ),
      body: ListView(
        padding: EdgeInsets.symmetric(
          horizontal: horizontalPadding,
          vertical: 16,
        ),
        children: [
          const AccountSyncSection(),
          const SizedBox(height: 24),

          SettingsSectionHeader(l10n.theme.toUpperCase()),
          Card(
            child: RadioGroup<ThemeMode>(
              // Per una palette custom è null: nessun indicatore nella
              // sezione Tema, la selezione resta solo nella Palette Colori.
              groupValue: selectedBaseMode,
              onChanged: (mode) {
                if (mode == ThemeMode.light) {
                  ref
                      .read(settingsProvider.notifier)
                      .setThemeId(AppTheme.baseLightThemeId);
                  ref
                      .read(settingsProvider.notifier)
                      .setThemeMode(ThemeMode.light);
                } else if (mode == ThemeMode.dark) {
                  ref
                      .read(settingsProvider.notifier)
                      .setThemeId(AppTheme.baseDarkThemeId);
                  ref
                      .read(settingsProvider.notifier)
                      .setThemeMode(ThemeMode.dark);
                } else if (mode == ThemeMode.system) {
                  ref
                      .read(settingsProvider.notifier)
                      .setThemeMode(ThemeMode.system);
                }
              },
              child: Column(
                children: [
                  RadioListTile<ThemeMode>(
                    title: Text(l10n.themeSystem),
                    secondary: const Icon(Icons.brightness_auto_rounded),
                    value: ThemeMode.system,
                  ),
                  RadioListTile<ThemeMode>(
                    title: Text(l10n.themeLight),
                    secondary: const Icon(Icons.light_mode_rounded),
                    value: ThemeMode.light,
                  ),
                  RadioListTile<ThemeMode>(
                    title: Text(l10n.themeDark),
                    secondary: const Icon(Icons.dark_mode_rounded),
                    value: ThemeMode.dark,
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(height: 24),

          SettingsSectionHeader(l10n.themePalette.toUpperCase()),
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 2,
              childAspectRatio: 2.2,
              crossAxisSpacing: 10,
              mainAxisSpacing: 10,
            ),
            itemCount: AppThemePalettes.all.length,
            itemBuilder: (context, index) {
              final palette = AppThemePalettes.all[index];
              final isSelected = activeThemeId == palette.id;

              return Semantics(
                button: true,
                selected: isSelected,
                child: Ink(
                  decoration: BoxDecoration(
                    color: palette.surface,
                    borderRadius: BorderRadius.circular(AppTheme.radiusMedium),
                    border: Border.all(
                      color: isSelected
                          ? palette.primary
                          : palette.border.withValues(alpha: 0.8),
                      width: isSelected ? 1.5 : 1,
                    ),
                  ),
                  child: InkWell(
                    onTap: () {
                      ref
                          .read(settingsProvider.notifier)
                          .setThemeId(palette.id);
                      ref
                          .read(settingsProvider.notifier)
                          .setThemeMode(
                            palette.brightness == Brightness.dark
                                ? ThemeMode.dark
                                : ThemeMode.light,
                          );
                    },
                    borderRadius: BorderRadius.circular(AppTheme.radiusMedium),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      child: Row(
                        children: [
                          Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Container(
                                width: 18,
                                height: 18,
                                decoration: BoxDecoration(
                                  color: palette.background,
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: palette.border,
                                    width: 1,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 4),
                              Container(
                                width: 18,
                                height: 18,
                                decoration: BoxDecoration(
                                  color: palette.primary,
                                  shape: BoxShape.circle,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(
                                  palette.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: palette.textPrimary,
                                    fontWeight: isSelected
                                        ? FontWeight.w600
                                        : FontWeight.w500,
                                    fontSize: 11.5,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  palette.brightness == Brightness.dark
                                      ? l10n.themeDark
                                      : l10n.themeLight,
                                  style: TextStyle(
                                    color: palette.textSecondary,
                                    fontSize: 11,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (isSelected)
                            Icon(
                              Icons.check_circle_rounded,
                              size: 18,
                              color: palette.primary,
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
          ),

          const SizedBox(height: 24),

          SettingsSectionHeader(l10n.language.toUpperCase()),
          Card(
            child: RadioGroup<String?>(
              groupValue: settings.locale?.languageCode,
              onChanged: (val) {
                if (val == null) {
                  ref.read(settingsProvider.notifier).setLocale(null);
                } else {
                  ref.read(settingsProvider.notifier).setLocale(Locale(val));
                }
              },
              child: Column(
                children: [
                  RadioListTile<String?>(
                    title: Text(l10n.languageSystem),
                    subtitle: const Text(
                      'Rileva automaticamente / Auto detect',
                    ),
                    value: null,
                  ),
                  RadioListTile<String?>(
                    title: Text(l10n.languageIt),
                    value: 'it',
                  ),
                  RadioListTile<String?>(
                    title: Text(l10n.languageEn),
                    value: 'en',
                  ),
                  RadioListTile<String?>(
                    title: Text(l10n.languageFr),
                    value: 'fr',
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(height: 24),

          SettingsSectionHeader(l10n.typography.toUpperCase()),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16.0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.fontFamily,
                    style: theme.textTheme.labelMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 8),
                  DropdownButtonFormField<String>(
                    initialValue: settings.fontFamily,
                    isExpanded: true,
                    items: [
                      for (final family in AppConstants.supportedFontFamilies)
                        DropdownMenuItem(
                          value: family,
                          child: Text(_fontFamilyLabels[family] ?? family),
                        ),
                    ],
                    onChanged: (family) {
                      if (family != null) {
                        ref
                            .read(settingsProvider.notifier)
                            .setFontFamily(family);
                      }
                    },
                  ),

                  const SizedBox(height: 8),

                  SwitchListTile.adaptive(
                    contentPadding: EdgeInsets.zero,
                    title: Text(l10n.applyFontToInterface),
                    subtitle: Text(l10n.applyFontToInterfaceDescription),
                    value: settings.applyFontGlobally,
                    onChanged: (value) {
                      ref
                          .read(settingsProvider.notifier)
                          .setApplyFontGlobally(value);
                    },
                  ),

                  const SizedBox(height: 12),

                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(l10n.fontSize, style: theme.textTheme.labelMedium),
                      Text(
                        '${settings.fontSize.toInt()} pt',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.mutedTextColor,
                        ),
                      ),
                    ],
                  ),
                  Slider(
                    value: settings.fontSize,
                    min: AppConstants.minFontSize,
                    max: AppConstants.maxFontSize,
                    divisions: 11,
                    onChanged: (val) {
                      ref.read(settingsProvider.notifier).setFontSize(val);
                    },
                  ),

                  const SizedBox(height: 12),

                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(l10n.lineHeight, style: theme.textTheme.labelMedium),
                      Text(
                        settings.lineHeight.toStringAsFixed(1),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.mutedTextColor,
                        ),
                      ),
                    ],
                  ),
                  Slider(
                    value: settings.lineHeight,
                    min: AppConstants.minLineHeight,
                    max: AppConstants.maxLineHeight,
                    divisions: 10,
                    onChanged: (val) {
                      ref.read(settingsProvider.notifier).setLineHeight(val);
                    },
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(height: 24),

          SettingsSectionHeader(l10n.hapticFeedback.toUpperCase()),
          Card(
            child: RadioGroup<HapticIntensity>(
              groupValue: settings.hapticIntensity,
              onChanged: (intensity) {
                if (intensity != null) {
                  ref
                      .read(settingsProvider.notifier)
                      .setHapticIntensity(intensity);
                }
              },
              child: const Column(
                children: [
                  RadioListTile<HapticIntensity>(
                    title: Text('Disattivata'),
                    subtitle: Text('Nessuna vibrazione'),
                    secondary: Icon(Icons.vibration_rounded),
                    value: HapticIntensity.off,
                  ),
                  RadioListTile<HapticIntensity>(
                    title: Text('Leggera (Default)'),
                    subtitle: Text(
                      'Un tocco impercettibile solo all\'inizio della selezione',
                    ),
                    secondary: Icon(Icons.vibration_rounded),
                    value: HapticIntensity.light,
                  ),
                  RadioListTile<HapticIntensity>(
                    title: Text('Forte'),
                    subtitle: Text('Feedback tattile più marcato'),
                    secondary: Icon(Icons.vibration_rounded),
                    value: HapticIntensity.strong,
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(height: 24),

          // Allegati: preferenza SOLO locale (non sincronizzata col server).
          SettingsSectionHeader(
            AttachmentStrings.of(context).settingsSection.toUpperCase(),
          ),
          Card(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                  child: Text(
                    AttachmentStrings.of(context).autoDownloadTitle,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                RadioGroup<AttachmentAutoDownload>(
                  groupValue: ref.watch(attachmentPrefsProvider),
                  onChanged: (value) {
                    if (value != null) {
                      ref.read(attachmentPrefsProvider.notifier).set(value);
                    }
                  },
                  child: Column(
                    children: [
                      RadioListTile<AttachmentAutoDownload>(
                        title: Text(AttachmentStrings.of(context).autoDownloadNever),
                        value: AttachmentAutoDownload.never,
                      ),
                      RadioListTile<AttachmentAutoDownload>(
                        title: Text(AttachmentStrings.of(context).autoDownloadSmall),
                        value: AttachmentAutoDownload.small,
                      ),
                      RadioListTile<AttachmentAutoDownload>(
                        title: Text(AttachmentStrings.of(context).autoDownloadAlways),
                        value: AttachmentAutoDownload.always,
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: Text(
                    AttachmentStrings.of(context).autoDownloadHint,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).mutedTextColor,
                    ),
                  ),
                ),
              ],
            ),
          ),

          const SizedBox(height: 24),

          SettingsSectionHeader(l10n.about.toUpperCase()),
          Card(
            child: Column(
              children: [
                // Solo desktop: su mobile non c'è tastiera fisica.
                if (isDesktopPlatform) ...[
                  ListTile(
                    leading: const Icon(Icons.keyboard_alt_outlined),
                    title: Text(DesktopStrings.of(context).keyboardShortcuts),
                    subtitle: Text(commandShortcutLabel(AppCommand.help)),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () => ShortcutsHelpDialog.show(context),
                  ),
                  const Divider(height: 1),
                ],
                ListTile(
                  leading: const Icon(Icons.info_outline_rounded),
                  title: Text(l10n.about),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () {
                    AboutCreditsDialog.show(context);
                  },
                ),
              ],
            ),
          ),

          const SizedBox(height: 32),
        ],
      ),
    );
  }
}
