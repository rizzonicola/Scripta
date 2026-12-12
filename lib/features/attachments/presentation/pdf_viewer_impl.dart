// UNICO file di `lib/` che importa `pdfrx` (PDFium nativo). Per una variante
// senza binari precompilati (es. F-Droid) basta sostituire QUESTO file con uno
// stub che mostra "PDF non supportato" e togliere la dipendenza dal pubspec:
// nessun altro file dell'app cambia.
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:pdfrx/pdfrx.dart';

import '../../../core/l10n/attachment_strings.dart';

/// Visualizzatore PDF (unica classe esposta del file). pdfrx inizializza
/// PDFium da solo al primo `PdfViewer`: nessun passo in `main()`.
class PdfDocumentView extends StatefulWidget {
  const PdfDocumentView({
    super.key,
    required this.file,
    this.initialPage = 1,
    this.onSaveCopy,
    this.showPageIndicator = true,
    this.onTap,
    this.onPageChanged,
  });

  final File file;

  /// Pagina da mostrare all'apertura (1 se il chiamante non ne conosce una).
  final int initialPage;

  /// "Salva una copia" mostrato quando il PDF non si apre.
  final VoidCallback? onSaveCopy;

  /// Visibilità del chip "Pagina X di Y" (gestita dal viewer a scomparsa).
  final bool showPageIndicator;

  /// Tocco semplice sul documento (non sul chip) senza selezione attiva:
  /// mostra/nasconde la barra. Con una selezione attiva il tocco la cancella.
  final VoidCallback? onTap;

  /// Chiamato a ogni cambio pagina: il chiamante aggiorna chip e posizione.
  final ValueChanged<int>? onPageChanged;

  @override
  State<PdfDocumentView> createState() => _PdfDocumentViewState();
}

class _PdfDocumentViewState extends State<PdfDocumentView> {
  final PdfViewerController _controller = PdfViewerController();
  late int _page = widget.initialPage;
  int _total = 0;

  Future<void> _goToPage(AttachmentStrings strings) async {
    final input = TextEditingController(text: '$_page');
    final value = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(strings.goToPage),
        content: TextField(
          controller: input,
          autofocus: true,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(hintText: strings.pageNumberHint),
          onSubmitted: (v) => Navigator.of(ctx).pop(int.tryParse(v.trim())),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(strings.cancel),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.of(ctx).pop(int.tryParse(input.text.trim())),
            child: Text(strings.open),
          ),
        ],
      ),
    );
    // Nessun dispose() qui: il dialog è ancora in animazione di chiusura e
    // userebbe il controller; senza listener non trattiene risorse native.
    if (value == null || _total == 0) return;
    await _controller.goToPage(pageNumber: value.clamp(1, _total));
  }

  @override
  Widget build(BuildContext context) {
    final strings = AttachmentStrings.of(context);
    final theme = Theme.of(context);
    // Ingresso 200 ms / uscita 140 ms: l'uscita più rapida non lascia il
    // contenuto "in attesa" e resta coerente con la barra del viewer.
    const enter = Duration(milliseconds: 200);
    const exit = Duration(milliseconds: 140);
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : (widget.showPageIndicator ? enter : exit);
    final curve = widget.showPageIndicator
        ? Curves.easeOutCubic
        : Curves.easeInCubic;
    return Stack(
      children: [
        PdfViewer.file(
          widget.file.path,
          controller: _controller,
          initialPageNumber: widget.initialPage,
          params: PdfViewerParams(
            // Durante pan e zoom i tile nitidi non partono a ogni frame: la
            // GPU trasla l'immagine già pronta e il tile arriva quando il
            // gesto si ferma, evitando rasterizzazioni e upload continui.
            behaviorControlParams: const PdfViewerBehaviorControlParams(
              partialImageLoadingDelay: Duration(milliseconds: 100),
            ),
            onViewerReady: (document, controller) {
              if (mounted) setState(() => _total = document.pages.length);
            },
            onPageChanged: (page) {
              if (page != null && mounted) {
                setState(() => _page = page);
                widget.onPageChanged?.call(page);
              }
            },
            // Solo il tocco semplice: long-press e doppio tocco restano a
            // pdfrx (selezione testo e zoom). Con una selezione attiva il tap
            // serve a cancellarla e non deve mostrare la barra; pdfrx invoca
            // questo callback prima di rimuoverla. `false` lascia passare il
            // tap, così è pdfrx a cancellare la selezione.
            onGeneralTap: (context, controller, details) {
              if (details.type == PdfViewerGeneralTapType.tap &&
                  !controller.textSelectionDelegate.hasSelectedText) {
                widget.onTap?.call();
              }
              return false;
            },
            errorBannerBuilder: (context, error, stackTrace, documentRef) =>
                Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          strings.cannotOpenPdf,
                          textAlign: TextAlign.center,
                          style: TextStyle(color: theme.colorScheme.error),
                        ),
                        if (widget.onSaveCopy != null) ...[
                          const SizedBox(height: 12),
                          FilledButton.tonal(
                            onPressed: widget.onSaveCopy,
                            child: Text(strings.saveCopy),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
          ),
        ),
        if (_total > 0)
          Positioned(
            left: 0,
            right: 0,
            bottom: 12,
            child: SafeArea(
              // Il chip è ancorato in basso: deve evitare solo la barra di
              // navigazione, non aggiungere spazio sopra o ai lati.
              top: false,
              left: false,
              right: false,
              child: IgnorePointer(
                ignoring: !widget.showPageIndicator,
                child: ExcludeSemantics(
                  excluding: !widget.showPageIndicator,
                  child: AnimatedSlide(
                    offset: widget.showPageIndicator
                        ? Offset.zero
                        : const Offset(0, 0.35),
                    duration: duration,
                    curve: curve,
                    child: AnimatedOpacity(
                      opacity: widget.showPageIndicator ? 1 : 0,
                      duration: duration,
                      curve: curve,
                      child: Center(
                        child: Material(
                          color: theme.colorScheme.surfaceContainerHigh
                              .withValues(alpha: 0.94),
                          surfaceTintColor: Colors.transparent,
                          elevation: 1,
                          shadowColor: theme.colorScheme.shadow,
                          clipBehavior: Clip.antiAlias,
                          shape: StadiumBorder(
                            side: BorderSide(
                              color: theme.colorScheme.outlineVariant
                                  .withValues(alpha: 0.5),
                            ),
                          ),
                          child: InkWell(
                            customBorder: const StadiumBorder(),
                            onTap: () => _goToPage(strings),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 10,
                              ),
                              child: Text(
                                strings.pageOf(_page, _total),
                                style: theme.textTheme.labelLarge?.copyWith(
                                  fontWeight: FontWeight.w600,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
