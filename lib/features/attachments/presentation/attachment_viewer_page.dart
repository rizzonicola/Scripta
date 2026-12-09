import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/l10n/attachment_strings.dart';
import '../models/attachment_model.dart';
import '../providers/attachment_content_provider.dart';
import '../providers/attachments_provider.dart';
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
  static const _chromeAutoHide = Duration(seconds: 3);
  static const _pageChipAutoHide = Duration(seconds: 2);
  static const _fadeDuration = Duration(milliseconds: 180);

  bool _barVisible = true;
  bool _chipVisible = true;
  Timer? _barTimer;
  Timer? _chipTimer;

  @override
  void initState() {
    super.initState();
    _scheduleBarHide(_chromeAutoHide);
    _scheduleChipHide(_chromeAutoHide);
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
    _barTimer?.cancel();
    _chipTimer?.cancel();
    super.dispose();
  }

  void _scheduleBarHide(Duration delay) {
    _barTimer?.cancel();
    _barTimer = Timer(delay, () {
      if (mounted && _barVisible) setState(() => _barVisible = false);
    });
  }

  void _scheduleChipHide(Duration delay) {
    _chipTimer?.cancel();
    _chipTimer = Timer(delay, () {
      if (mounted && _chipVisible) setState(() => _chipVisible = false);
    });
  }

  /// Tocco semplice: mostra o nasconde subito barra e chip.
  void _toggleChrome() {
    _barTimer?.cancel();
    _chipTimer?.cancel();
    if (_barVisible) {
      setState(() {
        _barVisible = false;
        _chipVisible = false;
      });
      return;
    }
    setState(() {
      _barVisible = true;
      _chipVisible = true;
    });
    _scheduleBarHide(_chromeAutoHide);
    _scheduleChipHide(_chromeAutoHide);
  }

  /// Cambio pagina: ricompare solo il chip, per un paio di secondi.
  void _onPageTurn() {
    if (!mounted) return;
    setState(() => _chipVisible = true);
    _scheduleChipHide(_pageChipAutoHide);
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

    // Stessa resa delle barre di sistema della shell: nessuna "striscia".
    final overlay = SystemUiOverlayStyle(
      statusBarColor: theme.scaffoldBackgroundColor,
      statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
      statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
      systemNavigationBarColor: theme.scaffoldBackgroundColor,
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
                  child: SafeArea(
                    child: _body(context, strings, model, content),
                  ),
                ),
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: IgnorePointer(
                    ignoring: !_barVisible,
                    child: AnimatedSwitcher(
                      duration: MediaQuery.disableAnimationsOf(context)
                          ? Duration.zero
                          : _fadeDuration,
                      switchInCurve: Curves.easeOutCubic,
                      switchOutCurve: Curves.easeOutCubic,
                      child: _barVisible
                          ? _buildBar(context, strings, model)
                          : const SizedBox.shrink(),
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
    return AppBar(
      title: Text(
        model?.name ?? '',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      actions: [
        if (model != null) ...[
          IconButton(
            icon: const Icon(Icons.file_download_outlined),
            tooltip: strings.saveCopy,
            onPressed: () => AttachmentActions.saveCopy(context, ref, model),
          ),
          PopupMenuButton<String>(
            tooltip: MaterialLocalizations.of(context).showMenuTooltip,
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
    );
  }

  Widget _body(
    BuildContext context,
    AttachmentStrings strings,
    AttachmentModel? model,
    AttachmentContentState content,
  ) {
    if (model == null) {
      return _Message(icon: Icons.error_outline_rounded, text: strings.fileMissing);
    }
    return switch (content) {
      ContentReady(:final file) =>
        model.kind == AttachmentKind.pdf
            ? PdfDocumentView(
                key: ValueKey(model.sha256),
                file: file,
                onSaveCopy: () =>
                    AttachmentActions.saveCopy(context, ref, model),
                showPageIndicator: _chipVisible,
                onTap: _toggleChrome,
                onPageTurn: _onPageTurn,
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
      ContentMissingOnServer() => _retry(strings, model, strings.missingOnServer),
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
                Text('${strings.formatSize(done)} / ${strings.formatSize(total)}'),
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
              FilledButton.tonal(onPressed: onAction, child: Text(actionLabel!)),
            ],
          ],
        ),
      ),
    );
  }
}
