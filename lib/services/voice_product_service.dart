import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../models/product.dart';
import 'ocr_service.dart';

/// Immutable draft parsed from voice dictation for [AddProductScreen].
/// Never auto-saves to server; only populates form fields for visual confirmation.
class VoiceProductDraft {
  final String? name;
  final String? unit;
  final double? costPrice;
  final double? retailPrice;
  final double? wholesalePrice;
  final ProductType? productType;
  final String? category;
  final String? transcript;

  const VoiceProductDraft({
    this.name,
    this.unit,
    this.costPrice,
    this.retailPrice,
    this.wholesalePrice,
    this.productType,
    this.category,
    this.transcript,
  });

  bool get hasAnyField =>
      (name != null && name!.isNotEmpty) ||
      costPrice != null ||
      retailPrice != null ||
      wholesalePrice != null ||
      unit != null ||
      productType != null;
}

sealed class VoiceParseState {
  const VoiceParseState();
}

class VoiceParseIdle extends VoiceParseState {
  const VoiceParseIdle();
}

class VoiceParseRecording extends VoiceParseState {
  final int elapsedSeconds;
  const VoiceParseRecording(this.elapsedSeconds);
}

class VoiceParseProcessing extends VoiceParseState {
  const VoiceParseProcessing();
}

class VoiceParseSuccess extends VoiceParseState {
  final VoiceProductDraft draft;
  const VoiceParseSuccess(this.draft);
}

class VoiceParseFailure extends VoiceParseState {
  final String message;
  const VoiceParseFailure(this.message);
}

class VoiceProductService {
  static const List<String> allowedUnits = [
    'шт',
    'кг',
    'л',
    'уп',
    'пач',
    'кор',
    'бутыл',
  ];

  static const String _prompt = '''
Ты голосовой помощник товароведа магазина и аптеки в Таджикистане (языки: таджикский, русский, смешанный).
Прослушай голосовую диктовку о товаре и извлеки ТОЛЬКО те поля, которые чётко прозвучали.
Верни СТРОГО валидный JSON-объект без Markdown и комментариев:
{
  "name": "название товара (сохраняй кириллицу/таджикские буквы ӯқғҳҷӣ и объём/фасовку, если названы)",
  "unit": "одно из: шт, кг, л, уп, пач, кор, бутыл (или null)",
  "costPrice": число закупочной цены (или null),
  "retailPrice": число розничной цены продажи (или null),
  "wholesalePrice": число оптовой цены (или null),
  "productType": "barcode" | "weight" | "internal" | null,
  "category": "категория, если названа, иначе null",
  "transcript": "краткая расшифровка сказанного"
}
Правила:
- Пиши название товара на кириллице (таджикской с буквами ӯқғҳҷӣ или русской, как принято в магазине, например: «Оби Сиёма 1.5л», «Қанди сафед», «Кола 1л»).
- Понимай разговорные таджикские и русские числа: «дую ним» = 2.5, «севу ним» = 3.5, «ҳашт сомону панҷоҳ дирам» = 8.50, «панҷоҳ дирам» = 0.50, «дувоздаҳу бист» = 12.20.
- "харид" / "закупка" / "гирифт" / "гирифтем" / "нархи аслӣ" -> costPrice.
- "фурӯш" / "мефурӯшем" / "продажа" / "чакана" / "розница" -> retailPrice.
- "оптом" / "яклухт" -> wholesalePrice.
- Если сказано "кило" / "кг" / "тарозу" / "весовой" -> unit="кг", productType="weight".
- Если сказано "дона" / "штук" -> unit="шт".
- Если сказано "литр" / "л" -> unit="л".
- Если сказано "пачка" -> unit="пач", "қуттӣ"/"коробка" -> unit="кор", "баста"/"упаковка" -> unit="уп", "бутылка"/"шиша" -> unit="бутыл".
- Ничего не выдумывай: если цена или поле не названы, ставь null.
''';

  /// Parses raw JSON text from Gemini (filtering markdown fences if present).
  static VoiceProductDraft? parseDraftFromRawText(String rawText) {
    final cleaned = _stripMarkdownFences(rawText);
    if (cleaned.isEmpty) return null;

    final start = cleaned.indexOf('{');
    final end = cleaned.lastIndexOf('}');
    if (start < 0 || end <= start) return null;

    final decoded = jsonDecode(cleaned.substring(start, end + 1));
    if (decoded is! Map<String, dynamic>) return null;

    final rawName = decoded['name']?.toString().trim();
    final name = (rawName != null && rawName.isNotEmpty && rawName.toLowerCase() != 'null')
        ? rawName
        : null;

    final unit = normalizeUnit(decoded['unit']?.toString());
    final costPrice = parsePositivePrice(decoded['costPrice']);
    final retailPrice = parsePositivePrice(decoded['retailPrice']);
    final wholesalePrice = parsePositivePrice(decoded['wholesalePrice']);
    final productType = parseProductType(decoded['productType']?.toString(), unit);

    final rawCat = decoded['category']?.toString().trim();
    final category = (rawCat != null && rawCat.isNotEmpty && rawCat.toLowerCase() != 'null')
        ? rawCat
        : null;

    final rawTranscript = decoded['transcript']?.toString().trim();
    final transcript =
        (rawTranscript != null && rawTranscript.isNotEmpty && rawTranscript.toLowerCase() != 'null')
            ? rawTranscript
            : null;

    final draft = VoiceProductDraft(
      name: name,
      unit: unit,
      costPrice: costPrice,
      retailPrice: retailPrice,
      wholesalePrice: wholesalePrice,
      productType: productType,
      category: category,
      transcript: transcript,
    );

    return draft.hasAnyField ? draft : null;
  }

  static String _stripMarkdownFences(String text) {
    var out = text.trim();
    if (out.startsWith('```')) {
      out = out.replaceFirst(RegExp(r'^```[a-zA-Z]*\s*'), '');
      out = out.replaceFirst(RegExp(r'\s*```$'), '');
    }
    return out.trim();
  }

  static double? parsePositivePrice(dynamic value) {
    if (value == null) return null;
    if (value is num) {
      final d = value.toDouble();
      return (d.isFinite && d > 0) ? d : null;
    }
    final normalized = value
        .toString()
        .trim()
        .replaceAll(',', '.')
        .replaceAll(RegExp(r'[^\d.]'), '');
    if (normalized.isEmpty) return null;
    final parsed = double.tryParse(normalized);
    if (parsed == null || !parsed.isFinite || parsed <= 0) return null;
    return parsed;
  }

  static String? normalizeUnit(String? raw) {
    if (raw == null) return null;
    final u = raw.trim().toLowerCase();
    if (u.isEmpty || u == 'null') return null;
    if (allowedUnits.contains(u)) return u;
    if (u.contains('кг') || u.contains('кило')) return 'кг';
    if (u.contains('шт') || u.contains('дона')) return 'шт';
    if (u == 'л' || u.contains('литр')) return 'л';
    if (u.contains('пач')) return 'пач';
    if (u.contains('кор') || u.contains('қут')) return 'кор';
    if (u.contains('уп')) return 'уп';
    if (u.contains('бут')) return 'бутыл';
    return null;
  }

  static ProductType? parseProductType(String? raw, String? normalizedUnit) {
    final t = raw?.trim().toLowerCase() ?? '';
    if (t == 'weight' || normalizedUnit == 'кг') return ProductType.weight;
    if (t == 'internal') return ProductType.internal;
    if (t == 'barcode') return ProductType.barcode;
    return null;
  }

  static String detectAudioMimeType(String filePath) {
    final lower = filePath.toLowerCase();
    if (lower.endsWith('.wav')) return 'audio/wav';
    if (lower.endsWith('.mp3')) return 'audio/mp3';
    if (lower.endsWith('.ogg')) return 'audio/ogg';
    if (lower.endsWith('.aac')) return 'audio/aac';
    return 'audio/mp4';
  }

  /// Sends recorded audio to Gemini and returns a [VoiceParseState] result.
  Future<VoiceParseState> transcribeAndParseAudio(
    String audioFilePath, {
    http.Client? client,
  }) async {
    final file = File(audioFilePath);
    if (!await file.exists()) {
      return const VoiceParseFailure('Аудиофайл не найден');
    }

    final bytes = await file.readAsBytes();
    if (bytes.length < 512) {
      return const VoiceParseFailure('Запись слишком короткая. Попробуйте говорить ближе к микрофону.');
    }

    final prefs = await SharedPreferences.getInstance();
    final savedKey = prefs.getString('gemini_api_key')?.trim() ?? '';
    final builtInKey = OcrService.defaultGeminiKey;
    final keysToTry = <String>[
      if (savedKey.length >= 15) savedKey,
      if (builtInKey.length >= 15 && builtInKey != savedKey) builtInKey,
    ];

    if (keysToTry.isEmpty) {
      return const VoiceParseFailure('Не задан GEMINI_API_KEY в настройках');
    }

    final mimeType = detectAudioMimeType(audioFilePath);
    final base64Audio = base64Encode(bytes);
    final httpClient = client ?? http.Client();
    final shouldCloseClient = client == null;

    String? lastError;

    try {
      for (final activeKey in keysToTry) {
        bool keyRejected = false;
        for (final modelName in kGeminiInvoiceModels) {
          try {
            final url = Uri.parse(
              'https://generativelanguage.googleapis.com/v1beta/models/$modelName:generateContent?key=$activeKey',
            );

            final response = await httpClient
                .post(
                  url,
                  headers: {'Content-Type': 'application/json'},
                  body: jsonEncode({
                    'contents': [
                      {
                        'parts': [
                          {'text': _prompt},
                          {
                            'inline_data': {
                              'mime_type': mimeType,
                              'data': base64Audio,
                            }
                          }
                        ]
                      }
                    ],
                    'generationConfig': {
                      'response_mime_type': 'application/json',
                      'maxOutputTokens': 1024,
                      'temperature': 0.0,
                    },
                  }),
                )
                .timeout(const Duration(seconds: 25));

            if (response.statusCode == 200) {
              final resJson = jsonDecode(response.body) as Map<String, dynamic>;
              final rawText = extractGeminiResponseText(resJson);
              final draft = parseDraftFromRawText(rawText);
              if (draft != null) {
                return VoiceParseSuccess(draft);
              }
              lastError = 'Не удалось распознать название или цену товара';
              break;
            } else if (response.statusCode == 401 || response.statusCode == 403) {
              lastError = 'Ошибка ключа Gemini (${response.statusCode})';
              keyRejected = true;
              break;
            } else {
              lastError = 'Ошибка сервера AI (${response.statusCode})';
            }
          } on TimeoutException {
            lastError = 'Таймаут распознавания ($modelName)';
          } catch (e) {
            lastError = 'Ошибка сети: $e';
          }
        }
        if (!keyRejected) break;
      }
    } finally {
      if (shouldCloseClient) {
        httpClient.close();
      }
    }

    return VoiceParseFailure(lastError ?? 'Не удалось распознать речь');
  }
}
