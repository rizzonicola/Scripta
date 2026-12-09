import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart'
    show
        LayerLink,
        RenderAnimatedOpacity,
        RenderBox,
        RenderFollowerLayer,
        RenderObject,
        RenderOffstage,
        RenderOpacity;

/// Nome del tipo privato con cui il `SelectionOverlay` di Flutter costruisce
/// ciascuna maniglia nell'overlay radice.
///
/// `flutter_md` non espone le maniglie, quindi si cercano per nome. È fragile
/// per costruzione: se Flutter lo rinomina, non si trova nessuna maniglia e
/// `_MarkdownRenderedViewState._selectionHandlesNeedRebuild` risponde
/// «ricostruisci» a ogni richiamo (al peggio un lampeggio). I build di release
/// non usano `--obfuscate`, quindi il nome resta leggibile.
const String _kSelectionHandleTypeName = '_SelectionHandleOverlay';

/// Stato reale di UNA maniglia di selezione: è dipinta oppure esiste solo
/// come widget?
///
/// Il widget `_SelectionHandleOverlay` resta montato anche quando non si
/// vede: il follower può non essere collegato ([isLinked]), l'opacità può
/// essere zero ([opacity]) o un antenato può essere `Offstage`
/// ([isOffstage]). Per questo si risale la catena dei `RenderObject` dalla
/// foglia alla radice moltiplicando le opacità e controllando follower
/// scollegati e `RenderOffstage`.
@immutable
class SelectionHandleStatus {
  const SelectionHandleStatus({
    required this.isLinked,
    required this.opacity,
    required this.isOffstage,
    this.rect,
    this.type,
    this.link,
  });

  /// `false` se la maniglia segue un `LayerLink` senza leader e non è
  /// configurata per mostrarsi da scollegata: il widget c'è ma non viene
  /// dipinto (tipicamente l'estremo della selezione non è montato).
  final bool isLinked;

  /// Opacità effettiva: prodotto di tutte le opacità (`FadeTransition`,
  /// `Opacity`) dalla foglia della maniglia alla radice dell'albero.
  final double opacity;

  /// `true` se un antenato è un `Offstage` attivo.
  final bool isOffstage;

  /// Rettangolo globale della maniglia vera e propria (la foglia, non l'area
  /// di tocco allargata), calcolato con la trasformazione dell'ULTIMO frame
  /// composto; `null` se non misurabile.
  final Rect? rect;

  /// Tipo della maniglia (`left`/`right`), se il widget lo espone. `null` per
  /// i fake dei test o se Flutter cambia la struttura interna.
  final TextSelectionHandleType? type;

  /// `LayerLink` della maniglia, letto dal widget o dal follower. Serve a
  /// conservare la maniglia VERA quando l'altra va tolta dalla stessa
  /// superficie.
  final LayerLink? link;

  /// La maniglia viene davvero dipinta (collegata, opaca, non fuori scena).
  /// Non dice dove: per quello vedi [isVisibleIn].
  bool get isPainted => isLinked && opacity > 0 && !isOffstage;

  /// [isPainted] e il rettangolo cade (almeno in parte) dentro [viewport].
  bool isVisibleIn(Rect viewport) {
    final handleRect = rect;
    return isPainted && handleRect != null && handleRect.overlaps(viewport);
  }

  @override
  String toString() =>
      'SelectionHandleStatus(type: $type, painted: $isPainted, '
      'linked: $isLinked, opacity: ${opacity.toStringAsFixed(2)}, '
      'offstage: $isOffstage, rect: $rect)';
}

/// Stato reale di TUTTE le maniglie di selezione presenti nell'overlay radice
/// (di norma 0 oppure 2: inizio e fine). Lista vuota se non ce n'è nessuna.
///
/// Il criterio per TROVARE le maniglie è per nome del tipo (vedi
/// [_kSelectionHandleTypeName]); quello che conta è però cosa si misura una
/// volta trovate: non «esiste», ma «è dipinta» ([SelectionHandleStatus]).
/// Se una maniglia non è analizzabile (render object assente, eccezione
/// durante la misura) è riportata come NON dipinta: l'errore è nella
/// direzione che ricostruisce l'overlay (al peggio un lampeggio) e non in
/// quella che lascia le maniglie nascoste.
List<SelectionHandleStatus> inspectSelectionHandles(BuildContext context) {
  final overlay = Overlay.maybeOf(context, rootOverlay: true);
  if (overlay == null) return const <SelectionHandleStatus>[];

  final statuses = <SelectionHandleStatus>[];
  void visit(Element element) {
    final candidate = element.widget;
    if (candidate is StatefulWidget &&
        candidate.runtimeType.toString() == _kSelectionHandleTypeName) {
      statuses.add(_statusOf(element));
      // Una maniglia non ne contiene altre: non serve scendere.
      return;
    }
    element.visitChildren(visit);
  }

  (overlay.context as Element).visitChildren(visit);
  return statuses;
}

SelectionHandleStatus _statusOf(Element element) {
  const unknown = SelectionHandleStatus(
    isLinked: false,
    opacity: 0,
    isOffstage: false,
  );
  try {
    final top = element.renderObject;
    if (top == null) return unknown;
    final leaf = _firstLeaf(top);

    TextSelectionHandleType? type;
    try {
      type =
          (element.widget as dynamic).type as TextSelectionHandleType?;
    } catch (_) {
      // Il fake dei test (o una futura versione di Flutter) non lo espone.
    }

    LayerLink? link;
    try {
      link =
          (element.widget as dynamic).handleLayerLink as LayerLink?;
    } catch (_) {
      // Si ripiega sul follower qui sotto.
    }

    var opacity = 1.0;
    var isLinked = true;
    var isOffstage = false;
    // Dalla foglia alla radice: la `FadeTransition` della maniglia sta SOTTO
    // il follower, `Offstage`/`Opacity` eventuali stanno SOPRA: risalendo si
    // incontrano tutti.
    for (RenderObject? node = leaf; node != null; node = node.parent) {
      if (node is RenderAnimatedOpacity) {
        opacity *= node.opacity.value;
      } else if (node is RenderOpacity) {
        opacity *= node.opacity;
      } else if (node is RenderOffstage) {
        if (node.offstage) {
          isOffstage = true;
        }
      } else if (node is RenderFollowerLayer) {
        link ??= node.link;
        if (!node.showWhenUnlinked && node.link.leader == null) {
          isLinked = false;
        }
      }
    }

    // Il rettangolo si misura su un DISCENDENTE del follower, mai sul
    // follower stesso: `RenderFollowerLayer.applyPaintTransform` applica la
    // trasformazione dell'ultimo frame composto ai figli, mentre la posizione
    // del follower nel suo genitore non sa nulla del leader.
    final Rect? rect = leaf is RenderBox && leaf.attached && leaf.hasSize
        ? leaf.localToGlobal(Offset.zero) & leaf.size
        : null;

    return SelectionHandleStatus(
      isLinked: isLinked,
      opacity: opacity,
      isOffstage: isOffstage,
      rect: rect,
      type: type,
      link: link,
    );
  } catch (_) {
    return unknown;
  }
}

/// Scende lungo il primo figlio di ogni `RenderObject` fino alla foglia: per
/// una maniglia è la catena Follower > FadeTransition > Container > ... >
/// disegno della maniglia, tutta a figlio singolo.
RenderObject _firstLeaf(RenderObject start) {
  var current = start;
  while (true) {
    RenderObject? first;
    current.visitChildren((child) {
      first ??= child;
    });
    final next = first;
    if (next == null) return current;
    current = next;
  }
}
