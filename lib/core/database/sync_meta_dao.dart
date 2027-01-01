import 'package:sqflite/sqflite.dart';

import 'app_database.dart';

/// Persiste il cursore di sincronizzazione (`last_synced_at`, unix millis
/// tempo SERVER) nella tabella locale `sync_meta`. È il valore che
/// [SyncNotifier] invia ad ogni richiesta di sync e aggiorna con
/// `SyncResponse.serverTime` alla fine di ogni round riuscito: determina sia
/// cosa il client considera "da inviare" (righe locali con `updated_at` >
/// cursore) sia cosa il server considera "da restituire" nella pull.
class SyncMetaDao {
  static const _cursorKey = 'last_synced_at';
  static const _accountIdentityKey = 'account_identity';
  static const _freshLibraryKey = 'local_library_v1';

  /// Vero se il database è stato creato da una versione che marca la libreria
  /// iniziale. I database preesistenti non hanno il marcatore: le loro righe
  /// senza identità non sono attribuibili con certezza a un account.
  Future<bool> hasFreshLibraryMarker() async {
    final db = await _db;
    final rows = await db.query(
      'sync_meta',
      where: 'key = ?',
      whereArgs: [_freshLibraryKey],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  Future<Database> get _db => AppDatabase.instance.db;

  Future<int> getSyncCursor() async {
    final db = await _db;
    final rows = await db.query(
      'sync_meta',
      where: 'key = ?',
      whereArgs: [_cursorKey],
      limit: 1,
    );
    if (rows.isEmpty) return 0;
    return int.tryParse(rows.first['value'] as String) ?? 0;
  }

  Future<void> setSyncCursor(int millis) async {
    final db = await _db;
    await db.insert('sync_meta', {
      'key': _cursorKey,
      'value': millis.toString(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Identità dell'ultimo account autenticato su questo dispositivo
  /// (`serverUrl|userId`). Resta in `sync_meta` anche dopo logout e 401:
  /// serve a riconoscere un cambio account e a NON applicare i dati di
  /// un'utenza sull'altra.
  Future<String?> getAccountIdentity() async {
    final db = await _db;
    final rows = await db.query(
      'sync_meta',
      where: 'key = ?',
      whereArgs: [_accountIdentityKey],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.first['value'] as String?;
  }

  Future<void> setAccountIdentity(String identity) async {
    final db = await _db;
    await db.insert('sync_meta', {
      'key': _accountIdentityKey,
      'value': identity,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  // --- Accesso generico chiave/valore -------------------------------------
  // `sync_meta` è già una tabella chiave/valore: lo stato WebDAV (segmentato
  // per identità, vedi WebDavStateStore) ci vive senza migrazione di schema.
  // Le chiavi devono essere prefissate dal chiamante (`webdav:v1:…`) per non
  // collidere con cursore/identità backend: le guardie sotto rifiutano
  // chiavi senza namespace, chiavi riservate e prefissi che le coprono.
  // `executor` permette di scrivere
  // dentro la transazione del chiamante (es. stato base WebDAV aggiornato
  // nella stessa transazione che applica le righe remote).

  /// Chiavi di proprietà del backend: l'accesso generico non deve poterle
  /// leggere, sovrascrivere o cancellare per prefisso.
  static const _reservedKeys = {
    _cursorKey,
    _accountIdentityKey,
    _freshLibraryKey,
  };

  static void _guardMetaKey(String key) {
    if (!key.contains(':') || _reservedKeys.contains(key)) {
      throw ArgumentError.value(
        key,
        'key',
        'chiave sync_meta generica deve avere namespace (es. webdav:v1:…) '
            'e non essere riservata',
      );
    }
  }

  static void _guardMetaPrefix(String prefix) {
    if (prefix.isEmpty ||
        _reservedKeys.any((reserved) => reserved.startsWith(prefix))) {
      throw ArgumentError.value(
        prefix,
        'prefix',
        'prefisso sync_meta vuoto o copre chiavi riservate',
      );
    }
  }

  Future<String?> getMetaValue(String key, {DatabaseExecutor? executor}) async {
    _guardMetaKey(key);
    final db = executor ?? await _db;
    final rows = await db.query(
      'sync_meta',
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.first['value'] as String?;
  }

  Future<void> setMetaValue(
    String key,
    String value, {
    DatabaseExecutor? executor,
  }) async {
    _guardMetaKey(key);
    final db = executor ?? await _db;
    await db.insert('sync_meta', {
      'key': key,
      'value': value,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> deleteMetaValue(String key, {DatabaseExecutor? executor}) async {
    _guardMetaKey(key);
    final db = executor ?? await _db;
    await db.delete('sync_meta', where: 'key = ?', whereArgs: [key]);
  }

  /// Cancella tutte le chiavi con [prefix] e restituisce quante ne ha
  /// rimosse. Confronto con `substr`, non `LIKE`: `%`/`_` in un prefisso non
  /// devono diventare wildcard. È il reset selettivo per trasporto: con
  /// prefisso `webdav:` non tocca cursore né identità backend.
  Future<int> deleteMetaByPrefix(
    String prefix, {
    DatabaseExecutor? executor,
  }) async {
    _guardMetaPrefix(prefix);
    final db = executor ?? await _db;
    return db.delete(
      'sync_meta',
      where: 'substr(key, 1, ?) = ?',
      whereArgs: [prefix.length, prefix],
    );
  }

  /// Azzera cursore e metadati di sync, conservando l'identità del NUOVO
  /// account (altrimenti il prossimo login non potrebbe più distinguerlo).
  /// Cancella TUTTA `sync_meta`, stato WebDAV incluso: è il wipe da cambio
  /// account backend, non il reset selettivo di un trasporto (per quello
  /// usare [deleteMetaByPrefix]).
  Future<void> clearSyncState({required String accountIdentity}) async {
    final db = await _db;
    await db.transaction((txn) async {
      await txn.delete('sync_meta');
      await txn.insert('sync_meta', {
        'key': _accountIdentityKey,
        'value': accountIdentity,
      });
    });
  }
}
