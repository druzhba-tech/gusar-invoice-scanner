import 'package:flutter_test/flutter_test.dart';
import 'package:gusar_invoice_scanner/models/product.dart';
import 'package:gusar_invoice_scanner/services/voice_product_service.dart';

void main() {
  group('VoiceProductService.parseDraftFromRawText', () {
    test('parses Tajik/Cyrillic product dictation with comma decimals', () {
      const raw = '''
```json
{
  "name": "Шӯрбои қаймоқӣ 500г",
  "unit": "кило",
  "costPrice": "12,50",
  "retailPrice": 16.0,
  "wholesalePrice": null,
  "productType": "weight",
  "category": "Маҳсулоти ширӣ",
  "transcript": "Шӯрбои қаймоқӣ 500г, кило, харид 12.50, фурӯш 16"
}
```
''';
      final draft = VoiceProductService.parseDraftFromRawText(raw);
      expect(draft, isNotNull);
      expect(draft!.name, 'Шӯрбои қаймоқӣ 500г');
      expect(draft.unit, 'кг');
      expect(draft.costPrice, 12.5);
      expect(draft.retailPrice, 16.0);
      expect(draft.wholesalePrice, isNull);
      expect(draft.productType, ProductType.weight);
      expect(draft.category, 'Маҳсулоти ширӣ');
    });

    test('rejects negative or zero prices and normalizes Tajik units', () {
      const raw = '''
{
  "name": "Кола 1.5л",
  "unit": "дона",
  "costPrice": -5,
  "retailPrice": 0,
  "wholesalePrice": "11.20"
}
''';
      final draft = VoiceProductService.parseDraftFromRawText(raw);
      expect(draft, isNotNull);
      expect(draft!.name, 'Кола 1.5л');
      expect(draft.unit, 'шт');
      expect(draft.costPrice, isNull);
      expect(draft.retailPrice, isNull);
      expect(draft.wholesalePrice, 11.2);
    });

    test('returns null when no useful fields are extracted', () {
      const raw = '{"name": "", "unit": null, "costPrice": null, "retailPrice": null}';
      expect(VoiceProductService.parseDraftFromRawText(raw), isNull);
    });
  });
}
