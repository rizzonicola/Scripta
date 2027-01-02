import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

/// Contratto condiviso dell'impronta del contenuto di una nota.
///
/// Unico punto di verità per schema, DAO, sync e verificatore in
/// background: chiunque calcoli, persista o confronti un'impronta usa
/// queste definizioni, così le aree non possono divergere.
///
/// Invarianti (valgono per ogni consumatore):
/// - L'impronta copre SOLO il contenuto testuale della nota
///   (`sha256(utf8(content))`, hex minuscolo, più la lunghezza in byte
///   UTF-8). Titolo, cartella, preferiti, ordine e ogni altro metadato
///   restano fuori e si confrontano separatamente: un cambio di soli
///   metadati non cambia l'impronta e non deve far saltare la nota.
/// - In dubbio non si salta mai una nota: impronta assente, malformata
///   o non verificata significa "ricalcola e tratta la nota come da
///   controllare", mai "uguale, ignorala". Il fallback è sempre il
///   percorso completo esistente (lettura e confronto del contenuto).
/// - Il verificatore in background è di sola manutenzione
///   dell'impronta: non tocca mai `dirty`, `updated_at` né `content`,
///   quindi non può generare traffico di sync né alterare la nota.
///
/// La formula è identica a quella storica di `webdav_mapping.dart`
/// (`noteContentHash`/`noteContentHashAndSize`): stessa codifica UTF-8,
/// stesso digest, stessa rappresentazione hex minuscola. Le aree sync
/// devono delegare qui invece di reimplementare il calcolo.

/// Nome della colonna che persiste l'hash hex del contenuto.
const String noteContentHashColumn = 'content_hash';

/// Nome della colonna che persiste la lunghezza UTF-8 del contenuto.
const String noteContentBytesColumn = 'content_bytes';

/// Chiave (tabella meta) del checkpoint del verificatore: ultima nota
/// già verificata, per riprendere senza ricominciare da capo.
const String noteHashCheckpointKey = 'notehash:v1:checkpoint';

/// Chiave (tabella meta) dell'istante di completamento dell'ultima
/// passata completa del verificatore.
const String noteHashCompletedAtKey = 'notehash:v1:completed_at';

final RegExp _noteContentHashPattern = RegExp(r'^[0-9a-f]{64}$');

/// Impronta di un contenuto: [hash] hex minuscolo e [bytes] lunghezza
/// UTF-8. Coppia inseparabile: si persiste e si confronta insieme.
class NoteContentFingerprint {
  const NoteContentFingerprint({required this.hash, required this.bytes});

  /// `sha256(utf8(content))` in hex minuscolo (64 caratteri).
  final String hash;

  /// Lunghezza del contenuto in byte UTF-8 (>= 0).
  final int bytes;

  /// True se la coppia è ben formata secondo [isValidNoteFingerprint].
  bool get isValid => isValidNoteFingerprint(hash, bytes);

  @override
  bool operator ==(Object other) =>
      other is NoteContentFingerprint &&
      other.hash == hash &&
      other.bytes == bytes;

  @override
  int get hashCode => Object.hash(hash, bytes);

  @override
  String toString() => 'NoteContentFingerprint($hash, $bytes)';
}

/// Calcola l'impronta di [content] con una sola codifica UTF-8.
NoteContentFingerprint computeNoteContentFingerprint(String content) {
  final bytes = utf8.encode(content);
  return NoteContentFingerprint(
    hash: sha256.convert(bytes).toString(),
    bytes: bytes.length,
  );
}

/// Predicato di validità per valori letti da persistenza (nullable):
/// hash hex minuscolo di 64 caratteri e byte non nulli e >= 0.
///
/// False significa "in dubbio": il chiamante deve ricalcolare dal
/// contenuto e non saltare la nota (vedi invarianti in testa al file).
bool isValidNoteFingerprint(String? hash, int? bytes) =>
    hash != null &&
    bytes != null &&
    bytes >= 0 &&
    _noteContentHashPattern.hasMatch(hash);
