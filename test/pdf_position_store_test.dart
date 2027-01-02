import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/database/attachments_dao.dart';
import 'package:scripta/features/attachments/providers/attachment_services_provider.dart';
import 'package:scripta/features/attachments/providers/attachments_provider.dart';
import 'package:scripta/features/attachments/services/attachment_store.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:scripta/core/constants/app_constants.dart';
import 'package:scripta/features/attachments/services/pdf_position_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('senza posizione salvata riparte dalla prima pagina', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    expect(await PdfPositionStore.read('a1'), 1);
  });

  test('salva e rilegge la pagina per singolo allegato', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await PdfPositionStore.write('a1', 7);
    expect(await PdfPositionStore.read('a1'), 7);
    expect(await PdfPositionStore.read('a2'), 1);
  });

  test('una pagina non valida non sostituisce la posizione salvata', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      '${AppConstants.prefPdfLastPagePrefix}a1': 0,
    });
    expect(await PdfPositionStore.read('a1'), 1);
    await PdfPositionStore.write('a1', 0);
    expect(await PdfPositionStore.read('a1'), 1);
  });

  test('remove cancella solo la posizione indicata', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await PdfPositionStore.write('a1', 3);
    await PdfPositionStore.write('a2', 5);
    await PdfPositionStore.remove('a1');
    expect(await PdfPositionStore.read('a1'), 1);
    expect(await PdfPositionStore.read('a2'), 5);
  });

  test('pruneOrphans rimuove solo le posizioni non più attive', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      '${AppConstants.prefPdfLastPagePrefix}attivo': 7,
      '${AppConstants.prefPdfLastPagePrefix}cancellato-altrove': 12,
      AppConstants.prefLocale: 'it',
    });
    await PdfPositionStore.pruneOrphans(() async => {'attivo'});
    expect(await PdfPositionStore.read('attivo'), 7);
    expect(await PdfPositionStore.read('cancellato-altrove'), 1);
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.containsKey(
        '${AppConstants.prefPdfLastPagePrefix}cancellato-altrove',
      ),
      isFalse,
    );
    expect(prefs.getString(AppConstants.prefLocale), 'it');
  });

  test('prune con snapshot vecchio non cancella posizione scritta dopo '
      'il suo avvio', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await PdfPositionStore.write('nuovo', 3);
    // Prune avviato (unawaited dal refresh) con snapshot vuoto: la
    // scrittura successiva è serializzata dopo il prune e vince.
    final pruning = PdfPositionStore.pruneOrphans(() async => <String>{});
    final writing = PdfPositionStore.write('nuovo', 7);
    await Future.wait([pruning, writing]);
    expect(await PdfPositionStore.read('nuovo'), 7);

    // Con rilettura fresca degli id attivi la posizione di un
    // allegato apparso dopo lo snapshot del refresh sopravvive.
    await PdfPositionStore.pruneOrphans(() async => {'nuovo'});
    expect(await PdfPositionStore.read('nuovo'), 7);
  });

  test('prune a ogni refresh: cancellazione remota senza riavvio', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    AppDatabase.ensureFactoryInitialized();
    await AppDatabase.instance.close();
    final tmp = await Directory.systemTemp.createTemp('scripta_pdf_prune_');
    AppDatabase.debugDatabasePathOverride = p.join(tmp.path, 'test.db');
    addTearDown(() async {
      await AppDatabase.instance.close();
      AppDatabase.debugDatabasePathOverride = null;
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    const id = '00000000-0000-4000-8000-000000000007';
    await AttachmentsDao().insert(
      const AttachmentRow(
        id: id,
        name: 'doc.pdf',
        folderId: null,
        kind: 'pdf',
        mime: 'application/pdf',
        sizeBytes: 10,
        sha256:
            'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        isFavorite: false,
        isPinned: false,
        createdAt: 1000,
        updatedAt: 2000,
        deletedAt: null,
        uploadState: 0,
      ),
    );
    await PdfPositionStore.write(id, 9);
    final container = ProviderContainer(
      overrides: [
        attachmentStoreProvider.overrideWithValue(
          AttachmentStore(
            rootProvider: () async => Directory(p.join(tmp.path, 'store')),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    final notifier = container.read(attachmentsProvider.notifier);
    await notifier.refreshFromDb();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(await PdfPositionStore.read(id), 9);

    // Cancellato da un altro dispositivo: tombstone nel DB, refresh
    // nella stessa sessione deve ripulire la posizione.
    await AttachmentsDao().softDelete(id, 9000);
    await notifier.refreshFromDb();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(await PdfPositionStore.read(id), 1);
  });

  test('clear cancella tutte le posizioni PDF e nient\'altro', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      '${AppConstants.prefPdfLastPagePrefix}a1': 3,
      '${AppConstants.prefPdfLastPagePrefix}a2': 5,
      AppConstants.prefLocale: 'it',
    });
    await PdfPositionStore.clear();
    expect(await PdfPositionStore.read('a1'), 1);
    expect(await PdfPositionStore.read('a2'), 1);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(AppConstants.prefLocale), 'it');
  });
}
