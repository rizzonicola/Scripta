import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/l10n/app_localizations.dart';
import '../../../core/utils/platform_utils.dart';
import '../providers/editor_provider.dart';

class FocusModeExitButton extends ConsumerStatefulWidget {
  const FocusModeExitButton({super.key});

  @override
  ConsumerState<FocusModeExitButton> createState() =>
      _FocusModeExitButtonState();
}

class _FocusModeExitButtonState extends ConsumerState<FocusModeExitButton> {
  bool _isHovered = false;
  bool _hasFocus = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final isHighlighted = _isHovered || _hasFocus;

    return AnimatedOpacity(
      duration: const Duration(milliseconds: 160),
      curve: Curves.easeOutCubic,
      opacity: isHighlighted
          ? 1.0
          : isDesktopPlatform
          ? 0.55
          : 0.78,
      child: Tooltip(
        message: l10n.exitFocusMode,
        child: Material(
          color: theme.colorScheme.surfaceContainerHighest.withValues(
            alpha: isHighlighted ? 0.92 : (isDark ? 0.55 : 0.7),
          ),
          shape: const CircleBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            customBorder: const CircleBorder(),
            focusColor: theme.colorScheme.primary.withValues(alpha: 0.16),
            onHover: (value) => setState(() => _isHovered = value),
            onFocusChange: (value) => setState(() => _hasFocus = value),
            onTap: () {
              ref.read(editorProvider.notifier).exitFocusMode();
            },
            child: SizedBox(
              width: 40,
              height: 40,
              child: Icon(
                Icons.fullscreen_exit_rounded,
                size: 19,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
