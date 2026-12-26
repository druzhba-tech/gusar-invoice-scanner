import 'package:flutter_test/flutter_test.dart';
import 'package:gusar_invoice_scanner/services/matching_service.dart';
import 'package:gusar_invoice_scanner/services/photo_retention_service.dart';

void main() {
  group('GScan MatchingService & PhotoRetentionService regressions', () {
    test('normalizes Tajik/Russian letters and unit weights/volumes consistently', () {
      expect(
        normalizeProductNameForMatch('Йогурт Азалия 0,650 кг'),
        equals(normalizeProductNameForMatch('Йогурт Азалия 650гр')),
      );
      expect(
        normalizeProductNameForMatch('Сок Добрий 0,5л'),
        equals(normalizeProductNameForMatch('Сок Добрый 500 мл')),
      );
      expect(
        normalizeProductNameForMatch('ООО "ШохАсар"'),
        equals(normalizeProductNameForMatch('ООО Шоҳасар')),
      );
      expect(
        normalizeProductNameForMatch('Чипсы 90гр'),
        equals(normalizeProductNameForMatch('Чипсы 90г')),
      );
    });

    test('distinguishes 12гр from 21г after normalization', () {
      expect(
        normalizeProductNameForMatch('Мармелоу "Косичка" 12гр'),
        isNot(equals(normalizeProductNameForMatch('Жевательный мармелад 21г'))),
      );
    });

    test('enforces 3-month (90-day) photo retention constant', () {
      expect(PhotoRetentionService.kPhotoRetentionDays, equals(90));
    });
  });
}
