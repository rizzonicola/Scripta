import 'dart:async';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/l10n/attachment_strings.dart';
import '../models/attachment_model.dart';
import '../providers/attachment_content_provider.dart';
import '../providers/attachments_provider.dart';
import '../services/pdf_position_store.dart';
import 'attachment_actions.dart';
import 'image_viewer.dart';
import 'pdf_viewer_impl.dart';

/// Visualizzatore a schermo intero di un allegato. Avvia il download se il
/// file non è ancora nello store e mostra avanzamento o errori recuperabili.
class AttachmentViewerPage extends ConsumerStatefulWidget {
  const AttachmentViewerPage({super.key, required this.attachmentId});

  final String attachmentId;

  @override
  ConsumerState<AttachmentViewerPage> createState() =>
      _AttachmentViewerPageState();
}

class _AttachmentViewerPageState extends ConsumerState<AttachmentViewerPage> {
  static const _pageChipAutoHide = Duration(seconds: 2);
  static const _enterDuration = Duration(milliseconds: 200);
  static const _exitDuration = Duration(milliseconds: 140);

  bool _barVisible = true;
  bool _chipVisible = true;
  bool _systemBarsHidden = false;
  int? _initialPage;
  Timer? _chipTimer;

  @override
  void initState() {
    super.initState();
    // La pagina salvata è letta prima di creare il viewer: passarla dopo
    // comporterebbe un salto visibile dalla prima pagina a quella ripresa.
    unawaited(
      PdfPositionStore.read(widget.attachmentId).then((page) {
        if (mounted) setState(() => _initialPage = page);
      }),
    );
    // Il download parte appena la pagina si apre, ignorando la policy di
    // auto-download (azione esplicita dell'utente). Se il file c'è già, il
    // servizio esce subito.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final content = ref.read(attachmentContentProvider(widget.attachmentId));
      if (content is! ContentReady) {
        unawaited(
          ref
              .read(attachmentsProvider.notifier)
              .requestDownload(widget.attachmentId),
        );
      }
    });
  }

  @override
  void dispose() {
    _chipTimer?.cancel();
    // Le barre di sistema sono globali per la finestra: se il viewer viene
    // chiuso mentre è a schermo intero vanno ripristinate per le altre pagine.
    if (_systemBarsHidden) unawaited(_SystemBars.show());
    super.dispose();
  }

  void _setSystemBarsHidden(bool hidden) {
    if (_systemBarsHidden == hidden) return;
    _systemBarsHidden = hidden;
    unawaited(hidden ? _SystemBars.hide() : _SystemBars.show());
  }

  /// Tocco semplice: mostra o nasconde subito barra, chip e barre di sistema.
  void _toggleChrome() {
    final visible = !_barVisible;
    _chipTimer?.cancel();
    setState(() {
      _barVisible = visible;
      _chipVisible = visible;
    });
    _setSystemBarsHidden(!visible);
  }

  /// Cambio pagina: con la barra nascosta ricompare solo il chip per due
  /// secondi; con la barra visibile il chip fa parte della chrome e resta.
  void _onPageTurn() {
    if (!mounted || _barVisible) return;
    _chipTimer?.cancel();
    setState(() => _chipVisible = true);
    _chipTimer = Timer(_pageChipAutoHide, () {
      if (mounted) setState(() => _chipVisible = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final strings = AttachmentStrings.of(context);
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final model = ref.watch(
      attachmentsByIdProvider.select((m) => m[widget.attachmentId]),
    );
    final content = ref.watch(attachmentContentProvider(widget.attachmentId));

    // Con la chrome visibile le barre hanno lo stesso colore della shell; con
    // la chrome nascosta diventano trasparenti, altrimenti su alcuni Android
    // resta una striscia colorata al posto della barra di stato.
    final barsColor = _barVisible
        ? theme.scaffoldBackgroundColor
        : Colors.transparent;
    final overlay = SystemUiOverlayStyle(
      statusBarColor: barsColor,
      statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
      statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
      systemNavigationBarColor: barsColor,
      systemNavigationBarIconBrightness: isDark
          ? Brightness.light
          : Brightness.dark,
      systemStatusBarContrastEnforced: false,
      systemNavigationBarContrastEnforced: false,
    );

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: overlay,
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.escape): () =>
              Navigator.of(context).maybePop(),
        },
        child: Focus(
          autofocus: true,
          child: Scaffold(
            backgroundColor: theme.scaffoldBackgroundColor,
            body: Stack(
              children: [
                Positioned.fill(
                  // A chrome nascosta il contenuto deve arrivare davvero al
                  // bordo superiore: alcuni Android non aggiornano subito gli
                  // inset dopo il hide e lascerebbero una striscia di sfondo.
                  child: MediaQuery.removePadding(
                    context: context,
                    removeTop: !_barVisible,
                    child: SafeArea(
                      child: _body(context, strings, model, content),
                    ),
                  ),
                ),
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: SafeArea(
                    bottom: false,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                      child: IgnorePointer(
                        ignoring: !_barVisible,
                        child: ExcludeSemantics(
                          excluding: !_barVisible,
                          child: AnimatedSlide(
                            offset: _barVisible
                                ? Offset.zero
                                : const Offset(0, -0.25),
                            duration: MediaQuery.disableAnimationsOf(context)
                                ? Duration.zero
                                : (_barVisible
                                      ? _enterDuration
                                      : _exitDuration),
                            curve: _barVisible
                                ? Curves.easeOutCubic
                                : Curves.easeInCubic,
                            child: AnimatedOpacity(
                              key: const ValueKey('viewerTopBar'),
                              opacity: _barVisible ? 1 : 0,
                              duration: MediaQuery.disableAnimationsOf(context)
                                  ? Duration.zero
                                  : (_barVisible
                                        ? _enterDuration
                                        : _exitDuration),
                              curve: _barVisible
                                  ? Curves.easeOutCubic
                                  : Curves.easeInCubic,
                              child: _buildBar(context, strings, model),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBar(
    BuildContext context,
    AttachmentStrings strings,
    AttachmentModel? model,
  ) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Material(
      color: colors.surfaceContainerHigh.withValues(alpha: 0.94),
      surfaceTintColor: Colors.transparent,
      elevation: 2,
      shadowColor: colors.shadow,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: colors.outlineVariant.withValues(alpha: 0.5)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
        child: Row(
          children: [
            IconButton(
              onPressed: () => Navigator.of(context).maybePop(),
              tooltip: MaterialLocalizations.of(context).backButtonTooltip,
              icon: const Icon(Icons.arrow_back_rounded),
            ),
            const SizedBox(width: 2),
            Expanded(
              child: Text(
                model?.name ?? '',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (model != null) ...[
              IconButton(
                icon: const Icon(Icons.file_download_outlined),
                tooltip: strings.saveCopy,
                onPressed: () =>
                    AttachmentActions.saveCopy(context, ref, model),
              ),
              PopupMenuButton<String>(
                tooltip: MaterialLocalizations.of(context).showMenuTooltip,
                icon: const Icon(Icons.more_vert_rounded),
                onSelected: (value) {
                  if (value == 'rename') {
                    AttachmentActions.rename(context, ref, model);
                  } else if (value == 'info') {
                    AttachmentActions.showInfo(context, model);
                  }
                },
                itemBuilder: (_) => [
                  PopupMenuItem<String>(
                    value: 'rename',
                    child: Text(strings.rename),
                  ),
                  PopupMenuItem<String>(
                    value: 'info',
                    child: Text(strings.info),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _body(
    BuildContext context,
    AttachmentStrings strings,
    AttachmentModel? model,
    AttachmentContentState content,
  ) {
    if (model == null) {
      return _Message(
        icon: Icons.error_outline_rounded,
        text: strings.fileMissing,
      );
    }
    return switch (content) {
      ContentReady(:final file) =>
        model.kind == AttachmentKind.pdf
            ? _initialPage == null
                  ? const Center(child: CircularProgressIndicator())
                  : PdfDocumentView(
                      key: ValueKey(model.sha256),
                      file: file,
                      initialPage: _initialPage!,
                      onSaveCopy: () =>
                          AttachmentActions.saveCopy(context, ref, model),
                      showPageIndicator: _chipVisible,
                      onTap: _toggleChrome,
                      onPageChanged: (page) {
                        _onPageTurn();
                        unawaited(
                          PdfPositionStore.write(widget.attachmentId, page),
                        );
                      },
                    )
            : ImageViewerView(
                key: ValueKey(model.sha256),
                file: file,
                isGif: model.mime == 'image/gif',
                onSaveCopy: () =>
                    AttachmentActions.saveCopy(context, ref, model),
                onTap: _toggleChrome,
              ),
      ContentDownloading(:final done, :final total) => _Downloading(
        done: done,
        total: total,
        strings: strings,
        onCancel: () {
          ref.read(attachmentsProvider.notifier).cancelTransfer(model.id);
          Navigator.of(context).maybePop();
        },
      ),
      ContentMissingOffline() => _retry(strings, model, strings.offline),
      ContentMissingOnServer() => _retry(
        strings,
        model,
        strings.missingOnServer,
      ),
      ContentCorrupted() => _retry(strings, model, strings.corrupted),
      ContentError() => _retry(strings, model, strings.genericError),
      ContentNotAvailableYet() => _Message(
        icon: Icons.cloud_off_outlined,
        text: strings.notAvailableYet,
      ),
    };
  }

  Widget _retry(AttachmentStrings strings, AttachmentModel model, String text) {
    return _Message(
      icon: Icons.cloud_off_outlined,
      text: text,
      actionLabel: strings.retry,
      onAction: () =>
          ref.read(attachmentsProvider.notifier).requestDownload(model.id),
    );
  }
}

class _Downloading extends StatelessWidget {
  const _Downloading({
    required this.done,
    required this.total,
    required this.strings,
    required this.onCancel,
  });

  final int done;
  final int total;
  final AttachmentStrings strings;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final value = total > 0 ? (done / total).clamp(0.0, 1.0) : null;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 320),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(strings.downloading),
              const SizedBox(height: 16),
              LinearProgressIndicator(value: value),
              const SizedBox(height: 8),
              if (total > 0)
                Text(
                  '${strings.formatSize(done)} / ${strings.formatSize(total)}',
                ),
              const SizedBox(height: 16),
              TextButton(onPressed: onCancel, child: Text(strings.cancel)),
            ],
          ),
        ),
      ),
    );
  }
}

class _Message extends StatelessWidget {
  const _Message({
    required this.icon,
    required this.text,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final String text;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 40, color: theme.colorScheme.onSurfaceVariant),
            const SizedBox(height: 12),
            Text(text, textAlign: TextAlign.center),
            if (actionLabel != null) ...[
              const SizedBox(height: 16),
              FilledButton.tonal(
                onPressed: onAction,
                child: Text(actionLabel!),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Barre di sistema del viewer. Su Android i flag legacy usati da
/// `SystemChrome` sono ignorati con targetSdk 36+, quindi si passa da
/// `WindowInsetsControllerCompat` nel runner; su iOS basta `SystemChrome`.
/// Su desktop non si tocca nulla.
class _SystemBars {
  static const _channel = OptionalMethodChannel('io.github.scripta/system_ui');

  static Future<void> hide() async {
    switch (defaultTargetPlatform) {
      case TargetPlatform.android:
        await _channel.invokeMethod<void>('setImmersive', true);
      case TargetPlatform.iOS:
        await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      case _:
        break;
    }
  }

  static Future<void> show() async {
    switch (defaultTargetPlatform) {
      case TargetPlatform.android:
        await _channel.invokeMethod<void>('setImmersive', false);
      case TargetPlatform.iOS:
        await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      case _:
        break;
    }
  }
}
