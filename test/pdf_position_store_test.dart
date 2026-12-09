import 'package:flutter_test/flutter_test.dart';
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
