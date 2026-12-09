import 'package:intl/intl.dart';

/// Data breve della lista note/allegati: ora per oggi, "12 mar" per l'anno
/// corrente, anno esplicito per gli anni precedenti (altrimenti ambiguo
/// ordinando per data di creazione).
String formatListDate(DateTime dt, String locale) {
  final now = DateTime.now();
  if (dt.year == now.year && dt.month == now.month && dt.day == now.day) {
    return DateFormat.Hm(locale).format(dt);
  }
  if (dt.year != now.year) return DateFormat.yMMMd(locale).format(dt);
  return DateFormat.MMMd(locale).format(dt);
}
