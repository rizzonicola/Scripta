import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Segnala l'attività dell'utente sulle note (scrittura nell'editor,
/// creazione, spostamento) a chi deve restare inattivo mentre l'utente
/// lavora, es. il controllo periodico dell'impronta.
///
/// Canale distinto da `noteMutationEventsProvider` di proposito: quello
/// sveglia la sync e NON deve ricevere ogni battitura dell'editor, che
/// ha già i suoi trigger di salvataggio/sync. Qui invece arriva proprio
/// la battitura: nessun consumatore deve farne partire una sync, serve
/// solo a rimandare il lavoro di manutenzione in background.
class NoteActivityEvents extends ChangeNotifier {
  void notifyActivity() => notifyListeners();
}

final noteActivityEventsProvider = Provider<NoteActivityEvents>((ref) {
  final events = NoteActivityEvents();
  ref.onDispose(events.dispose);
  return events;
});
