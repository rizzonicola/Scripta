/// Confronto alfabetico "naturale": le sequenze di cifre sono confrontate
/// come numeri, quindi "Nota 2" precede "Nota 10".
///
/// Le stringhe devono arrivare già minuscole. Condiviso fra l'ordinamento
/// delle note e la lista mista note+allegati, che altrimenti divergerebbero.
int compareNaturalTitles(String a, String b) {
  var i = 0;
  var j = 0;
  while (i < a.length && j < b.length) {
    final aCode = a.codeUnitAt(i);
    final bCode = b.codeUnitAt(j);
    final aIsDigit = _isAsciiDigit(aCode);
    final bIsDigit = _isAsciiDigit(bCode);

    if (aIsDigit && bIsDigit) {
      final aStart = i;
      final bStart = j;
      while (i < a.length && _isAsciiDigit(a.codeUnitAt(i))) {
        i++;
      }
      while (j < b.length && _isAsciiDigit(b.codeUnitAt(j))) {
        j++;
      }
      // Gli zeri iniziali non cambiano il valore ("01" == "1").
      var aSignificant = aStart;
      while (aSignificant < i - 1 && a.codeUnitAt(aSignificant) == 0x30) {
        aSignificant++;
      }
      var bSignificant = bStart;
      while (bSignificant < j - 1 && b.codeUnitAt(bSignificant) == 0x30) {
        bSignificant++;
      }
      final aLength = i - aSignificant;
      final bLength = j - bSignificant;
      if (aLength != bLength) return aLength < bLength ? -1 : 1;
      final numeric = a
          .substring(aSignificant, i)
          .compareTo(b.substring(bSignificant, j));
      if (numeric != 0) return numeric;
      continue;
    }

    if (aCode != bCode) return aCode < bCode ? -1 : 1;
    i++;
    j++;
  }
  return (a.length - i).compareTo(b.length - j);
}

bool _isAsciiDigit(int codeUnit) => codeUnit >= 0x30 && codeUnit <= 0x39;
