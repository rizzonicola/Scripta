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
}
