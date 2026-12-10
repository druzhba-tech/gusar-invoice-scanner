import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/invoice_document.dart';
import '../models/invoice_item.dart';
import '../utils/image_utils.dart';
import '../utils/cyrillic_decoder.dart';
import 'invoice_template_service.dart';
import 'api_service.dart';

/// Защита от устаревших дат с бумажных накладных (например 2024-01-01 из 1С),
/// чтобы проведённая сегодня накладная не улетала в конец таблицы gusar.tj.
DateTime sanitizeOcrInvoiceDate(DateTime? parsed, {DateTime? now}) {
  final ref = now ?? DateTime.now();
  if (parsed == null) return ref;
  if (parsed.isBefore(ref.subtract(const Duration(days: 30)))) return ref;
  if (parsed.isAfter(ref.add(const Duration(days: 2)))) return ref;
  return parsed;
}

/// Определение корректного MIME-типа файла накладной для Gemini Vision API
String detectInvoiceMimeType(String filePath) {
  final lower = filePath.toLowerCase();
  if (lower.endsWith('.pdf')) return 'application/pdf';
  if (lower.endsWith('.png')) return 'image/png';
  if (lower.endsWith('.webp')) return 'image/webp';
  return 'image/jpeg';
}

/// Безопасное извлечение JSON-ответа из Gemini (пропускает блоки `thought: true` в моделях Thinking)
String extractGeminiResponseText(Map<String, dynamic> resJson) {
  final candidates = resJson['candidates'];
  if (candidates is! List || candidates.isEmpty) return '';
  final parts = candidates[0]?['content']?['parts'];
  if (parts is! List || parts.isEmpty) return '';

  String fallback = '';
  for (final p in parts) {
    if (p is! Map) continue;
    final text = p['text']?.toString() ?? '';
    if (text.trim().isEmpty) continue;
    if (p['thought'] == true) continue;
    fallback = text;
    if (text.contains('{')) {
      return text;
    }
  }
  return fallback;
}

/// Актуальный список рабочих моделей Gemini Vision (без закрытой gemini-2.5-flash)
const List<String> kGeminiInvoiceModels = [
  'gemini-3.8-flash',
  'gemini-3.5-flash-lite',
  'gemini-3.1-flash-lite',
  'gemini-3.1-flash-lite-preview',
];

class OcrService {
  static final OcrService _instance = OcrService._internal();
  factory OcrService() => _instance;
  OcrService._internal();

  String lastUsedEngine = 'unknown';
  String? lastAiError;

  final TextRecognizer _mlKitRecognizer = TextRecognizer(script: TextRecognitionScript.latin);
  final InvoiceTemplateService _templateService = InvoiceTemplateService();

  // Безопасная передача ключей через --dart-define (CI Secrets) или Настройки приложения — без хардкода в репозитории
  static String get defaultGeminiKey =>
      const String.fromEnvironment('GEMINI_API_KEY', defaultValue: '').trim();

  static String get defaultYandexKey =>
      const String.fromEnvironment('YANDEX_API_KEY', defaultValue: '').trim();

  static String get defaultYandexFolderId =>
      const String.fromEnvironment('YANDEX_FOLDER_ID', defaultValue: '').trim();

  Future<Map<String, String>> _getAiConfig() async {
    final prefs = await SharedPreferences.getInstance();
    var savedGeminiKey = prefs.getString('gemini_api_key')?.trim() ?? '';
    if (savedGeminiKey.isEmpty || savedGeminiKey.length < 15) {
      savedGeminiKey = defaultGeminiKey;
    }
    var savedYandexKey = prefs.getString('yandex_api_key')?.trim() ?? '';
    if (savedYandexKey.isEmpty || savedYandexKey.length < 15) {
      savedYandexKey = defaultYandexKey;
    }
    var savedYandexFolderId = prefs.getString('yandex_folder_id')?.trim() ?? '';
    if (savedYandexFolderId.isEmpty) {
      savedYandexFolderId = defaultYandexFolderId;
    }

    final savedProvider = prefs.getString('ai_provider');
    final activeProvider = savedProvider ?? (savedGeminiKey.isNotEmpty ? 'gemini' : 'yandex');

    return {
      'provider': activeProvider,
      'gemini_key': savedGeminiKey,
      'yandex_key': savedYandexKey,
      'yandex_folder_id': savedYandexFolderId,
    };
  }

  // 1. Быстрое локальное извлечение текста через Google ML Kit (Офлайн)
  Future<String> extractTextOffline(String imagePath) async {
    try {
      final inputImage = InputImage.fromFilePath(imagePath);
      final RecognizedText recognizedText = await _mlKitRecognizer.processImage(inputImage);
      return recognizedText.text;
    } catch (e) {
      print('ML Kit offline OCR error: $e');
      return '';
    }
  }

  // 2. Интеллектуальный разбор накладных через Vision AI / ML Kit
  Future<InvoiceDocument?> parseInvoiceWithVisionAi(List<String> imagePaths) async {
    // 0. Авто-выравнивание ориентации (если лист сфотографирован боком) для 100% точности Yandex Vision
    final List<String> preparedPaths = [];
    for (var p in imagePaths) {
      if (!p.toLowerCase().endsWith('.pdf')) {
        try {
          final straightened = await ImageUtils.autoStraightenInvoiceImage(
            File(p),
            recognizer: _mlKitRecognizer,
          );
          preparedPaths.add(straightened.path);
        } catch (_) {
          preparedPaths.add(p);
        }
      } else {
        preparedPaths.add(p);
      }
    }

    // ШАГ 0.5: ПРОВЕРКА ЗАПОМНЕННОГО ШАБЛОНА ПОСТАВЩИКА (только как подсказка для Vision AI — НЕ заменяет ИИ!)
    lastUsedEngine = 'unknown';
    lastAiError = null;
    await _templateService.init();
    SupplierInvoiceTemplate? knownTemplate;
    if (preparedPaths.isNotEmpty && !preparedPaths.first.toLowerCase().endsWith('.pdf')) {
      try {
        final quickSampleText = await extractTextOffline(preparedPaths.first);
        knownTemplate = _templateService.detectTemplateFromOcrText(quickSampleText);
      } catch (_) {}
    }

    final config = await _getAiConfig();
    final activeProvider = config['provider'] ?? 'gemini';
    final yandexKey = config['yandex_key'] ?? defaultYandexKey;
    final geminiKey = config['gemini_key'] ?? defaultGeminiKey;
    final yandexFolderId = config['yandex_folder_id'] ?? defaultYandexFolderId;

    InvoiceDocument? doc;

    // 1. Всегда сначала вызываем облачный Vision AI (Gemini с резервом на Yandex),
    // т.к. локальный ML Kit (latin) не поддерживает кириллицу и искажает наименования!
    if (activeProvider == 'gemini' || yandexKey.isEmpty) {
      if (geminiKey.trim().length >= 15 || defaultGeminiKey.trim().length >= 15) {
        doc = await _parseWithGemini(
          preparedPaths,
          geminiKey.trim().length >= 15 ? geminiKey : defaultGeminiKey,
          template: knownTemplate,
          originalPaths: preparedPaths,
        );
      }
      if ((doc == null || doc.items.isEmpty) && yandexKey.isNotEmpty) {
        doc = await parseInvoiceWithYandexVision(
          preparedPaths,
          yandexKey,
          folderId: yandexFolderId,
          originalPaths: preparedPaths,
        );
        if (doc != null && doc.items.isNotEmpty) {
          lastUsedEngine = 'yandex_ocr';
        }
      }
    } else {
      if (yandexKey.isNotEmpty) {
        doc = await parseInvoiceWithYandexVision(
          preparedPaths,
          yandexKey,
          folderId: yandexFolderId,
          originalPaths: preparedPaths,
        );
        if (doc != null && doc.items.isNotEmpty) {
          lastUsedEngine = 'yandex_ocr';
        }
      }
      if ((doc == null || doc.items.isEmpty) && (geminiKey.trim().length >= 15 || defaultGeminiKey.trim().length >= 15)) {
        doc = await _parseWithGemini(
          preparedPaths,
          geminiKey.trim().length >= 15 ? geminiKey : defaultGeminiKey,
          template: knownTemplate,
          originalPaths: preparedPaths,
        );
      }
    }

    // 2. Fallback: если облачные нейросети не ответили — локальный офлайн-парсер (с явным флагом для предупреждения в UI)
    if (doc == null || doc.items.isEmpty) {
      doc = await _fallbackLocalParse(preparedPaths);
      if (doc.items.isNotEmpty) {
        lastUsedEngine = 'mlkit_offline';
      }
    }

    // 3.1. АВТО-ВОССТАНОВЛЕНИЕ ОРИЕНТАЦИИ (MULTI-ANGLE AUTO-RECOVERY):
    // Если накладная сфотографирована боком и первый проход дал 0 товаров —
    // поворачиваем снимок на 90 градусов и пробуем распознать снова через Yandex Vision -> Gemini -> ML Kit
    if ((doc == null || doc.items.isEmpty) && preparedPaths.isNotEmpty) {
      final List<String> currentTryPaths = List<String>.from(preparedPaths);
      for (int rotationAttempt = 1; rotationAttempt <= 3; rotationAttempt++) {
        final List<String> nextRotatedPaths = [];
        for (var p in currentTryPaths) {
          if (!p.toLowerCase().endsWith('.pdf')) {
            try {
              final rotated = await ImageUtils.rotateImage90Degrees(File(p));
              nextRotatedPaths.add(rotated.path);
            } catch (_) {
              nextRotatedPaths.add(p);
            }
          } else {
            nextRotatedPaths.add(p);
          }
        }
        currentTryPaths.clear();
        currentTryPaths.addAll(nextRotatedPaths);

        InvoiceDocument? retryDoc;
        if (yandexKey.isNotEmpty) {
          retryDoc = await parseInvoiceWithYandexVision(
            currentTryPaths,
            yandexKey,
            folderId: yandexFolderId,
            originalPaths: currentTryPaths,
          );
        }
        if ((retryDoc == null || retryDoc.items.isEmpty) && geminiKey.trim().length >= 15) {
          retryDoc = await _parseWithGemini(
            currentTryPaths,
            geminiKey,
            template: knownTemplate,
            originalPaths: currentTryPaths,
          );
        }
        if (retryDoc == null || retryDoc.items.isEmpty) {
          retryDoc = await _fallbackLocalParse(currentTryPaths);
        }
        if (retryDoc.items.isNotEmpty) {
          doc = retryDoc;
          break;
        }
      }
    }

    // ШАГ ФИНАЛЬНЫЙ: ПРИМЕНЯЕМ ШАБЛОН ПОСТАВЩИКА К ДОКУМЕНТУ
    if (doc != null) {
      final tmpl = knownTemplate ?? _templateService.findTemplateForSupplier(doc.supplierName);
      if (tmpl != null) {
        _templateService.applyTemplateToDocument(doc, tmpl);
      }
    }

    return doc;
  }

  int _toInt(dynamic v) {
    if (v is num) return v.toInt();
    if (v == null) return 0;
    return int.tryParse(v.toString().trim()) ?? 0;
  }

  double _toDouble(dynamic v) {
    if (v is num) return v.toDouble();
    if (v == null) return 0.0;
    return double.tryParse(v.toString().trim().replaceAll(',', '.')) ?? 0.0;
  }

  List<String> _groupYandexBlocksByRows(List<dynamic> blocks) {
    // 1. Определяем доминирующую ориентацию страницы (ANGLE_0, ANGLE_90, ANGLE_180, ANGLE_270),
    // так как фото с камеры телефона могут иметь вертикальную развёртку (ANGLE_90 / ANGLE_270),
    // где строки таблицы идут вдоль оси X, а колонки — вдоль оси Y.
    final Map<String, int> orientationCounts = {};
    for (var b in blocks) {
      final lines = b['lines'] as List<dynamic>? ?? [];
      for (var l in lines) {
        final orient = l['orientation']?.toString() ?? 'ANGLE_0';
        orientationCounts[orient] = (orientationCounts[orient] ?? 0) + 1;
      }
    }
    String dominantOrientation = 'ANGLE_0';
    int maxCount = 0;
    orientationCounts.forEach((k, v) {
      if (v > maxCount) {
        maxCount = v;
        dominantOrientation = k;
      }
    });

    final List<_OcrLineBox> rawLines = [];
    for (var b in blocks) {
      final lines = b['lines'] as List<dynamic>? ?? [];
      for (var l in lines) {
        final text = l['text']?.toString().replaceAll(RegExp(r'[\r\n]+'), ' ').trim() ?? '';
        if (text.isEmpty) continue;
        final vertices = l['boundingBox']?['vertices'] as List<dynamic>? ?? [];
        if (vertices.isNotEmpty) {
          final xs = vertices.map((v) => _toDouble(v['x'])).toList();
          final ys = vertices.map((v) => _toDouble(v['y'])).toList();
          final left = xs.reduce((a, b) => a < b ? a : b);
          final right = xs.reduce((a, b) => a > b ? a : b);
          final top = ys.reduce((a, b) => a < b ? a : b);
          final bottom = ys.reduce((a, b) => a > b ? a : b);

          double uTop = top;
          double uBottom = bottom;
          double uLeft = left;
          double uRight = right;

          if (dominantOrientation == 'ANGLE_90') {
            uTop = -right;
            uBottom = -left;
            uLeft = top;
            uRight = bottom;
          } else if (dominantOrientation == 'ANGLE_270') {
            uTop = left;
            uBottom = right;
            uLeft = -bottom;
            uRight = -top;
          } else if (dominantOrientation == 'ANGLE_180') {
            uTop = -bottom;
            uBottom = -top;
            uLeft = -right;
            uRight = -left;
          }

          rawLines.add(_OcrLineBox(text: text, top: uTop, bottom: uBottom, left: uLeft, right: uRight));
        } else {
          rawLines.add(_OcrLineBox(text: text, top: rawLines.length * 30.0, bottom: rawLines.length * 30.0 + 20.0, left: 0, right: 100));
        }
      }
    }

    rawLines.sort((a, b) {
      final topDiff = a.top.compareTo(b.top);
      return topDiff != 0 ? topDiff : a.left.compareTo(b.left);
    });

    final List<List<_OcrLineBox>> rows = [];
    for (var line in rawLines) {
      List<_OcrLineBox>? bestRow;
      double bestOverlapY = 0.0;
      for (var row in rows) {
        bool hasHorizontalOverlap = false;
        for (var existing in row) {
          final overlapX = (line.right < existing.right ? line.right : existing.right) -
              (line.left > existing.left ? line.left : existing.left);
          final minW = line.width < existing.width ? line.width : existing.width;
          if (minW > 0 && (overlapX / minW) > 0.25) {
            hasHorizontalOverlap = true;
            break;
          }
        }
        if (hasHorizontalOverlap) continue;

        final rowTop = row.map((b) => b.top).reduce((a, b) => a < b ? a : b);
        final rowBottom = row.map((b) => b.bottom).reduce((a, b) => a > b ? a : b);
        final overlapY = (line.bottom < rowBottom ? line.bottom : rowBottom) -
            (line.top > rowTop ? line.top : rowTop);
        final minH = line.height < (rowBottom - rowTop) ? line.height : (rowBottom - rowTop);

        if (minH > 0 && (overlapY / minH) >= 0.35) {
          if (overlapY > bestOverlapY) {
            bestOverlapY = overlapY;
            bestRow = row;
          }
        }
      }
      if (bestRow != null) {
        bestRow.add(line);
      } else {
        rows.add([line]);
      }
    }

    final List<String> grouped = [];
    for (final row in rows) {
      row.sort((a, b) => a.left.compareTo(b.left));
      final rowText = row.map((l) => l.text).join('\t').trim();
      if (rowText.length >= 2) {
        grouped.add(rowText);
      }
    }
    return grouped;
  }

  // =========================================================================
  // РАСПОЗНАВАНИЕ ЧЕРЕЗ YANDEX CLOUD VISION OCR (КИРИЛЛИЦА / РУС / ТАДЖ)
  // =========================================================================
  Future<InvoiceDocument?> parseInvoiceWithYandexVision(
    List<String> imagePaths,
    String apiKey, {
    String? folderId,
    List<String>? originalPaths,
  }) async {
    try {
      final List<String> extractedLines = [];
      final List<String> fallbackBlockLines = [];

      for (var path in imagePaths) {
        final File sourceFile = File(path);
        final File uploadFile = path.toLowerCase().endsWith('.pdf')
            ? sourceFile
            : await ImageUtils.prepareImageForAiUpload(sourceFile);
        final bytes = await uploadFile.readAsBytes();
        final base64Image = base64Encode(bytes);
        final lowerPath = uploadFile.path.toLowerCase();
        final mimeType = lowerPath.endsWith('.png')
            ? 'PNG'
            : (lowerPath.endsWith('.pdf') ? 'PDF' : 'JPEG');

        final url = Uri.parse('https://ocr.api.cloud.yandex.net/ocr/v1/recognizeText');

        // Пробуем сначала переданный ключ, а при ошибке авторизации/каталога — встроенный рабочий сервисный ключ
        final List<Map<String, String>> credAttempts = [
          {'key': apiKey.trim(), 'folder': (folderId ?? '').trim()},
          if (apiKey.trim() != defaultYandexKey || (folderId ?? '').trim() != defaultYandexFolderId)
            {'key': defaultYandexKey, 'folder': defaultYandexFolderId},
          {'key': defaultYandexKey, 'folder': ''},
        ];

        Map<String, dynamic>? textAnnotation;

        for (final cred in credAttempts) {
          final String useKey = cred['key'] ?? '';
          if (useKey.isEmpty) continue;
          final String useFolder = cred['folder'] ?? '';

          for (final modelName in ['table', 'page']) {
            try {
              final headers = {
                'Content-Type': 'application/json',
                'Authorization': 'Api-Key $useKey',
                'x-data-logging-enabled': 'true',
                if (useFolder.isNotEmpty) 'x-folder-id': useFolder,
              };

              final body = jsonEncode({
                'mimeType': mimeType,
                'languageCodes': ['ru', 'en'],
                'model': modelName,
                'content': base64Image,
              });

              final response = await http.post(url, headers: headers, body: body).timeout(const Duration(seconds: 30));
              if (response.statusCode == 200) {
                final resJson = jsonDecode(response.body);
                final ann = resJson['result']?['textAnnotation'] as Map<String, dynamic>?;
                final blocks = ann?['blocks'] as List<dynamic>? ?? [];
                final tables = ann?['tables'] as List<dynamic>? ?? [];
                if (blocks.isNotEmpty || tables.isNotEmpty) {
                  textAnnotation = ann;
                  break;
                }
              } else {
                print('Yandex OCR ($modelName) status ${response.statusCode}: ${response.body}');
                if (response.statusCode == 401 || response.statusCode == 403) {
                  break; // Переходим к следующей паре ключ/folder
                }
              }
            } catch (e) {
              print('Yandex OCR ($modelName) request error: $e');
            }
          }
          if (textAnnotation != null) break;
        }

        if (textAnnotation != null) {
          final blocks = textAnnotation['blocks'] as List<dynamic>? ?? [];
          final pageBlockRows = _groupYandexBlocksByRows(blocks);
          fallbackBlockLines.addAll(pageBlockRows);

          // Добавляем только шапку документа (без строки заголовков самой таблицы, чтобы не дублировать её перед tables)
          for (var br in pageBlockRows.take(8)) {
            final lower = br.toLowerCase();
            final isTableHeaderRow = lower.contains('наименован') ||
                lower.contains('кол-во') ||
                lower.contains('количество') ||
                lower.contains('цена') ||
                lower.contains('скидк') ||
                lower.contains('ед.изм');
            if (!isTableHeaderRow &&
                (lower.contains('накладн') ||
                    lower.contains('поставщик') ||
                    lower.contains('чдмм') ||
                    lower.contains('ооо') ||
                    lower.contains('дата'))) {
              extractedLines.add(br);
            }
          }

          // 1. Извлекаем ячейки таблиц с разделителем табуляции '\t' для сохранения точных границ колонок
          final tables = textAnnotation['tables'] as List<dynamic>? ?? [];
          if (tables.isNotEmpty) {
            for (var t in tables) {
              final cells = t['cells'] as List<dynamic>? ?? [];
              final Map<int, List<Map<String, dynamic>>> rowMap = {};
              for (var c in cells) {
                final rIdx = _toInt(c['rowIndex']);
                rowMap.putIfAbsent(rIdx, () => []).add(c as Map<String, dynamic>);
              }
              final sortedRows = rowMap.keys.toList()..sort();
              for (var r in sortedRows) {
                final cellsInRow = rowMap[r]!;
                cellsInRow.sort((a, b) => _toInt(a['columnIndex']).compareTo(_toInt(b['columnIndex'])));
                final rowStr = cellsInRow
                    .map((c) => c['text']?.toString().replaceAll(RegExp(r'[\r\n\t]+'), ' ').trim() ?? '')
                    .where((s) => s.isNotEmpty)
                    .join('\t');
                if (rowStr.isNotEmpty) {
                  extractedLines.add(rowStr);
                }
              }
            }
          }

          // 2. Если табличная структура не выделилась, используем сгруппированные строки из блоков
          if (tables.isEmpty && pageBlockRows.isNotEmpty) {
            extractedLines.addAll(pageBlockRows);
          }
        }
      }

      InvoiceDocument? tableDoc;
      if (extractedLines.isNotEmpty) {
        tableDoc = _parseUnifiedLines(extractedLines, originalPaths ?? imagePaths);
      }
      InvoiceDocument? blockDoc;
      if (fallbackBlockLines.isNotEmpty) {
        blockDoc = _parseUnifiedLines(fallbackBlockLines, originalPaths ?? imagePaths);
      }

      if (tableDoc != null && blockDoc != null) {
        // Если таблица захватила только шапку или меньше позиций, чем полный разбор строк — выбираем более полный результат
        if (blockDoc.items.length > tableDoc.items.length) {
          return blockDoc;
        }
        return tableDoc;
      }
      if (tableDoc != null && tableDoc.items.isNotEmpty) return tableDoc;
      if (blockDoc != null) return blockDoc;
    } catch (e) {
      print('Yandex Vision error: $e');
    }
    return null;
  }

  // =========================================================================
  // РАСПОЗНАВАНИЕ ЧЕРЕЗ GOOGLE GEMINI FLASH (VISION AI) С ПОДСКАЗКОЙ ШАБЛОНА
  // =========================================================================
  Future<InvoiceDocument?> _parseWithGemini(
    List<String> imagePaths,
    String apiKey, {
    SupplierInvoiceTemplate? template,
    List<String>? originalPaths,
  }) async {
    try {
      final List<Map<String, dynamic>> parts = [];

      final systemInstruction = '''
Ты профессиональный финансовый аудитор и высокоточный парсер товарных накладных (ТОРГ-12, счетов-фактур, товарных и кассовых чеков) розничной торговли в Таджикистане.
Твоя задача — извлечь СТРОГО данные строк ТАБЛИЦЫ ТОВАРОВ и ничего лишнего. Поддерживай русский и таджикский языки (ҳ, ҷ, ӣ, ӯ, ғ, қ).

КРИТИЧЕСКИ ВАЖНЫЕ ПРАВИЛА РАЗБОРА СТОЛБЦОВ И ТАБЛИЦЫ:
1. ТОВАРЫ ВСЕГДА НАХОДЯТСЯ СТРОГО В ТАБЛИЦЕ ТОВАРОВ:
   - Таблица начинается после строки заголовков: "№", "Наименование", "Кол-во", "Цена", "Сумма" (или аналоги: "Номи мол", "Миқдор", "Нарх", "Маблағ").
   - Таблица заканчивается строкой "Итого" / "Всего к оплате" / "Ҳамагӣ" / "Ҷамъ".

2. КАТЕГОРИЧЕСКИ ЗАПРЕЩЕНО извлекать в "items" строки подвала или шапки:
   - ЗАПРЕЩЕНО добавлять строки: "Итого", "Всего", "В том числе НДС", "Ҳамагӣ", "Ҷамъ", "Отпустил", "Принял", "Сдал", "Бухгалтер", "Печать", "MToro", "wT.".
   - ЗАПРЕЩЕНО превращать номера счетов, телефоны, артикулы или ИНН в товары или цены!

3. ПРАВИЛА ДЛЯ СТОЛБЦОВ ЦЕН И СКИДОК:
   - Если в таблице есть столбцы "Цена без скидки", "Скидка %" и "Цена со скидкой" (или "Отпускная цена") -> в "buy_price" СТРОГО извлекай ФАКТИЧЕСКУЮ ЦЕНУ ЗА 1 ШТ ПОСЛЕ СКИДКИ (цену к оплате)!
   - Если указана "Цена" (например 5 сомони) и "Скидка %" (например 5%), то "buy_price" = Цена со скидкой (4.75), а "total_price" = Итого со скидкой (Кол-во * 4.75).
   - Никогда не путай цену за единицу и общую сумму по строке!

4. ПРАВИЛА ДЛЯ СТОЛБЦОВ КОЛИЧЕСТВА, УПАКОВОК И ТЕРМОЧЕКОВ (A * B = C):
   - Если в накладной есть столбец "Упаковка" / "Кол-во мест" (например: 1 упаковка) и столбец "Кол-во" (например: 6 шт, цена 5, скидка 5%, цена со скидкой 4.75, итого 28.50) -> в "quantity" СТРОГО извлекай ИТОГОВОЕ КОЛИЧЕСТВО ШТУК (например 6 шт, либо Упак * Шт_в_упак, чтобы quantity * buy_price == total_price)!
   - КАТЕГОРИЧЕСКИ ЗАПРЕЩЕНО включать количество упаковок ("1 упаковка", "1 уп") в название товара "name"!
   - Не путай числа из названий товаров (например "17", "710N", "2448", "450г", "200 гр/18 шт") с количеством!
   - КРИТИЧЕСКИ ВАЖНО ДЛЯ ТЕРМОЧЕКОВ БЕЗ ТАБЛИЦЫ (формат "A * B = C", например "9,61 * 74,9 = 719,789" или "10 * 8,5 = 85"):
     * Левое число до знака "*" (A) — это ВСЕГДА "quantity" (количество/вес, например 9.61 или 10), а правое число после знака "*" (B) — это ВСЕГДА "buy_price" (цена закупки, например 74.90 или 8.50)!
     * НИКОГДА не меняй местами A и B! Для товаров со словом "шт" / "дона" количество ("quantity") почти всегда целое число (10), а не дробное (8.5).
     * ИГНОРИРУЙ рукописные розничные цены, дописанные ручкой рядом с печатным текстом (например 32, 20, 24, 10, 80, 37, 64).

5. БОНУСНЫЕ / СКИДОЧНЫЕ ТОВАРЫ БЕЗ ЦЕНЫ В КОНЦЕ СПИСКА:
   - Если в конце списка есть товары, выданные в качестве скидки/бонуса/акции БЕЗ ЦЕНЫ (или с ценой 0 / скидкой 100%, где указано только количество) -> обязательно включи их в массив "items" с их точным наименованием "name", количеством "quantity", и "buy_price": 0, "total_price": 0 (система автоматически прибавит это количество к основному товару сверху и пересчитает себестоимость).

6. СТРОГОЕ МАТЕМАТИЧЕСКОЕ РАВЕНСТВО:
   - Для КАЖДОЙ платной позиции ОБЯЗАТЕЛЬНО должно выполняться: "total_price" = "quantity" * "buy_price" (с учетом округлений до 2 знаков).
   - "total_amount" документа СТРОГО равен сумме всех "total_price" (значение из строки "Итого" / "Ҳамагӣ").

7. СТОЛБЕЦ ЕДИНИЦ ИЗМЕРЕНИЯ И НАИМЕНОВАНИЕ:
   - Значения "шт", "шт.", "wT.", "wT", "дона", "компл", "кг", "литр", "упак", "упаковка" — это СТРОГО "unit" (единица измерения)!
   - КАТЕГОРИЧЕСКИ ЗАПРЕЩЕНО помещать "wT.", "шт", "дона", "упаковка" в название товара "name"!
   - Название товара ("name") — это ВСЕГДА полное текстовое наименование из графы Товар/Наименование (например: "Принтер HP LaserJet 1020 C5911A A4", "Сканер Bear Paw 2448 TA Pro").

Верни СТРОГО валидный JSON:
{
  "supplier_name": "Название поставщика или 'Поставщик'",
  "invoice_number": "Номер накладной или 'б/н'",
  "invoice_date": "YYYY-MM-DD",
  "total_amount": 37516.18,
  "items": [
    {
      "name": "Монитор 17\" Samsung 710N (SKN) TFT",
      "quantity": 5.0,
      "unit": "шт",
      "buy_price": 5465.24,
      "total_price": 27326.20,
      "barcode": null
    }
  ]
}
''';

      parts.add({'text': systemInstruction});

      // Если найден шаблон поставщика — передаем нейросети подсказку структуры для ускорения
      if (template != null) {
        final hint = _templateService.buildAiTemplatePromptHint(template);
        parts.add({'text': hint});
      }

      for (var filePath in imagePaths) {
        final File sourceFile = File(filePath);
        final File uploadFile = filePath.toLowerCase().endsWith('.pdf')
            ? sourceFile
            : await ImageUtils.prepareImageForAiUpload(sourceFile);
        final bytes = await uploadFile.readAsBytes();
        final base64Image = base64Encode(bytes);
        parts.add({
          'inline_data': {
            'mime_type': detectInvoiceMimeType(uploadFile.path),
            'data': base64Image,
          }
        });
      }

      // Пробуем сначала переданный ключ; если в телефоне остался старый/истёкший ключ,
      // автоматически переключаемся на встроенный рабочий ключ из APK (defaultGeminiKey).
      final List<String> keysToTry = [
        if (apiKey.trim().length >= 15) apiKey.trim(),
        if (defaultGeminiKey.trim().length >= 15 && defaultGeminiKey.trim() != apiKey.trim())
          defaultGeminiKey.trim(),
      ];
      if (keysToTry.isEmpty) {
        lastAiError = 'Не задан GEMINI_API_KEY';
        return null;
      }

      for (final activeKey in keysToTry) {
        bool keyRejected = false;
        for (var modelName in kGeminiInvoiceModels) {
          // Для перегруженной модели 3.8-flash делаем 1 быструю попытку (12с), чтобы сразу перейти к быстрым lite-моделям
          final bool isFastFailModel = modelName == 'gemini-3.8-flash';
          final int maxAttempts = isFastFailModel ? 1 : 2;
          final Duration reqTimeout = Duration(seconds: isFastFailModel ? 12 : 35);

          for (int attempt = 0; attempt < maxAttempts; attempt++) {
            try {
              final url = Uri.parse(
                'https://generativelanguage.googleapis.com/v1beta/models/$modelName:generateContent?key=$activeKey',
              );

              final response = await http.post(
                url,
                headers: {'Content-Type': 'application/json'},
                body: jsonEncode({
                  'contents': [
                    {'parts': parts}
                  ],
                  'generationConfig': {
                    'response_mime_type': 'application/json',
                    'maxOutputTokens': 16384,
                    'temperature': 0.0,
                  }
                }),
              ).timeout(reqTimeout);

              if (response.statusCode == 200) {
                final resJson = jsonDecode(response.body) as Map<String, dynamic>;
                final rawText = extractGeminiResponseText(resJson);
                if (rawText.trim().isEmpty) {
                  lastAiError = '$modelName вернул пустой ответ';
                  break;
                }
                final cleanJson = _cleanAndRepairJson(rawText);
                final data = jsonDecode(cleanJson);

                final doc = _buildDocumentFromJson(data, originalPaths ?? imagePaths);
                if (doc.items.isNotEmpty) {
                  lastUsedEngine = 'gemini:$modelName';
                  lastAiError = null;
                  return doc;
                }
                lastAiError = '$modelName: 0 строк в таблице';
                break;
              } else if (response.statusCode == 401 || response.statusCode == 403) {
                lastAiError = 'Ошибка ключа Gemini (${response.statusCode})';
                print('Gemini Auth Error (${response.statusCode})');
                keyRejected = true;
                break;
              } else if (response.statusCode == 400) {
                final bodyLower = response.body.toLowerCase();
                if (bodyLower.contains('api key') || bodyLower.contains('api_key_invalid')) {
                  lastAiError = 'Неверный ключ Gemini (400)';
                  keyRejected = true;
                  break;
                }
                lastAiError = 'Gemini $modelName HTTP 400';
                break;
              } else if ((response.statusCode == 503 || response.statusCode == 429) && attempt + 1 < maxAttempts) {
                lastAiError = 'Gemini $modelName перегружен (${response.statusCode})';
                await Future.delayed(const Duration(milliseconds: 900));
                continue;
              } else {
                lastAiError = 'Gemini $modelName HTTP ${response.statusCode}';
                print('Gemini $modelName Error: ${response.statusCode}, switching to next model...');
                break;
              }
            } catch (e) {
              lastAiError = 'Gemini $modelName: $e';
              print('Gemini $modelName attempt ${attempt + 1} failed: $e');
              if (attempt + 1 < maxAttempts) {
                await Future.delayed(const Duration(milliseconds: 900));
                continue;
              }
              break;
            }
          }
          if (keyRejected) break;
        }
      }
      return null;
    } catch (e) {
      print('Gemini Vision error: $e');
      return null;
    }
  }

  InvoiceDocument _buildDocumentFromJson(Map<String, dynamic> data, List<String> imagePaths) {
    final List<InvoiceItem> items = [];
    final rawItems = data['items'] as List<dynamic>? ?? [];

    final stopKeywords = [
      'итого', 'всего', 'всего наименований', 'всего наиме', 'ҳамагӣ', 'ҷамъ', 'ндс', 'mtoro', 'wt.', 
      'отпустил', 'принял', 'сдал', 'бухгалтер', 'подпись', 'печать', 'м.п.',
      'наименовани', 'haumehoba', 'haumeho', 'сумма к оплате', 'вcero', 'bcero'
    ];

    double extractedTotalFromFooter = (data['total_amount'] as num?)?.toDouble() ?? 0.0;

    for (var i = 0; i < rawItems.length; i++) {
      final it = rawItems[i];
      var rawName = it['name']?.toString().trim() ?? '';
      final lowerName = rawName.toLowerCase();

      // 1. Отсеиваем служебные строки подвала и мусор
      bool isStopword = false;
      for (var stop in stopKeywords) {
        if (lowerName == stop || lowerName.startsWith('$stop:') || lowerName.startsWith('$stop ') || lowerName.contains('в том числе ндс')) {
          isStopword = true;
          final rowTotal = (it['total_price'] as num?)?.toDouble() ?? (it['buy_price'] as num?)?.toDouble() ?? 0.0;
          if (rowTotal > 0 && extractedTotalFromFooter <= 0) {
            extractedTotalFromFooter = rowTotal;
          }
          break;
        }
      }
      if (isStopword) continue;

      // 2. Очистка от лидирующих номеров строк: "1. Монитор" -> "Монитор"
      rawName = rawName.replaceAll(RegExp(r'^[0-9]+[\.\)\s\-]+\s*'), '').trim();
      rawName = rawName.replaceAll(RegExp(r'^[\|\:\;\,\.\-\_]+'), '').trim();

      // 3. Проверка на минимальную длину и валидность
      if (rawName.length < 2 || lowerName == 'wt.' || lowerName == 'mtoro:' || lowerName == 'mtoro') {
        continue;
      }

      var qty = (it['quantity'] as num?)?.toDouble() ?? 1.0;
      var price = (it['buy_price'] as num?)?.toDouble() ?? 0.0;
      var total = (it['total_price'] as num?)?.toDouble() ?? 0.0;
      final discountPct = (it['discount_percent'] as num?)?.toDouble() ?? 0.0;

      // 4. Математическая нормализация с учётом скидок и защита от перепутывания колонок
      if (total <= 0 && qty > 0 && price > 0) {
        if (discountPct > 0 && discountPct < 100) {
          price = double.parse((price * (1.0 - discountPct / 100.0)).toStringAsFixed(2));
        }
        total = double.parse((qty * price).toStringAsFixed(2));
      } else if (price <= 0 && qty > 0 && total > 0) {
        price = double.parse((total / qty).toStringAsFixed(2));
      } else if (qty <= 0 && price > 0 && total > 0) {
        qty = double.parse((total / price).toStringAsFixed(2));
      } else if (qty > 100 && price > 0 && price <= 50 && total > 0 && (qty - total).abs() <= 1.0) {
        final temp = qty;
        qty = price;
        price = temp;
      } else if (qty > 0 && price > 0 && total > 0) {
        final undiscountedTotal = qty * price;
        if (discountPct > 0 && discountPct < 100 && (undiscountedTotal - total).abs() <= 1.0) {
          // Если в total_price попала сумма без скидки, применяем скидку
          total = double.parse((undiscountedTotal * (1.0 - discountPct / 100.0)).toStringAsFixed(2));
          price = double.parse((total / qty).toStringAsFixed(2));
        } else if ((undiscountedTotal - total).abs() > 0.05) {
          // Если итоговая сумма меньше qty * price (скидка уже учтена в сумме) — пересчитываем цену со скидкой!
          if (total < undiscountedTotal && total >= undiscountedTotal * 0.45) {
            price = double.parse((total / qty).toStringAsFixed(2));
          } else if ((total / qty - price).abs() < (total / price - qty).abs()) {
            price = double.parse((total / qty).toStringAsFixed(2));
          } else {
            total = double.parse(undiscountedTotal.toStringAsFixed(2));
          }
        }
      }

      // Защита от перепутывания кол-ва и цены для штучных товаров на термочеках (напр. 8.5 шт x 10.00 -> 10 шт x 8.50)
      final rawUnitStr = (it['unit']?.toString() ?? 'шт').toLowerCase().trim();
      final isPieceUnit = rawUnitStr == 'шт' || rawUnitStr == 'шт.' || rawUnitStr == 'дона' ||
          RegExp(r'(?:^|\s)шт\.?(?:\s|$)', caseSensitive: false).hasMatch(rawName);
      if (isPieceUnit &&
          qty > 0 &&
          price >= 1 &&
          price <= 1000 &&
          (qty - qty.roundToDouble()).abs() > 0.001 &&
          (price - price.roundToDouble()).abs() < 0.001) {
        final tmp = qty;
        qty = price;
        price = tmp;
      }

      if (qty > 0 && (price > 0 || total > 0 || (price == 0 && total == 0 && qty <= 500))) {
        items.add(InvoiceItem(
          id: 'item_${DateTime.now().millisecondsSinceEpoch}_$i',
          rawName: rawName,
          quantity: qty,
          unit: it['unit']?.toString() ?? 'шт',
          buyPrice: price,
          totalPrice: total > 0 ? total : double.parse((qty * price).toStringAsFixed(2)),
          barcode: it['barcode']?.toString(),
        ));
      }
    }

    // Объединение бесплатных (бонусных/скидочных) товаров без цены с основными позициями выше
    _mergeBonusItemsIntoMainItems(items);

    final double computedTotal = items.fold<double>(0.0, (double sum, i) => sum + i.totalPrice);
    final double totalAmount = (extractedTotalFromFooter > 0 && (extractedTotalFromFooter - computedTotal).abs() <= 1.0)
        ? extractedTotalFromFooter
        : (computedTotal > 0 ? computedTotal : extractedTotalFromFooter);

    return InvoiceDocument(
      id: 'doc_${DateTime.now().millisecondsSinceEpoch}',
      storeId: ApiService().currentStoreId > 0 ? ApiService().currentStoreId : 1,
      accountUsername: ApiService().currentUsername.isNotEmpty ? ApiService().currentUsername : null,
      supplierName: data['supplier_name']?.toString() ?? 'Поставщик',
      invoiceNumber: '',
      incomingNumber: data['invoice_number']?.toString() ?? 'б/н',
      invoiceDate: sanitizeOcrInvoiceDate(
        data['invoice_date'] != null ? DateTime.tryParse(data['invoice_date'].toString()) : null,
      ),
      totalAmount: double.parse(totalAmount.toStringAsFixed(2)),
      items: items,
      pagePhotos: imagePaths,
    );
  }

  List<String> _splitGluedRow(String rawRow) {
    var trimmed = rawRow.trim();
    if (trimmed.isEmpty) return [];

    final List<String> subRows = [];
    if (trimmed.contains('|')) {
      final parts = trimmed.split('|');
      for (var p in parts) {
        final pt = p.trim();
        if (pt.length >= 2) {
          subRows.add(pt);
        }
      }
    } else {
      subRows.add(trimmed);
    }

    final List<String> result = [];
    for (var sr in subRows) {
      // Ищем склейку нескольких товаров: "(Код) Кол-во НовоеИмя"
      // например: "(Br120) 1 MaHro..."
      final splitPattern = RegExp(r'(\([A-Za-zА-Яа-я0-9\-_]+\)\s+\d+(?:[\.,]\d+)?)\s+(?=[A-ZА-ЯЁ][a-zа-яA-ZА-Я])');
      final matches = splitPattern.allMatches(sr).toList();
      if (matches.isNotEmpty) {
        int lastPos = 0;
        for (var m in matches) {
          final endOfItem = m.end;
          final part = sr.substring(lastPos, endOfItem).trim();
          if (part.isNotEmpty) {
            result.add(part);
          }
          lastPos = endOfItem;
        }
        if (lastPos < sr.length) {
          final remainder = sr.substring(lastPos).trim();
          if (remainder.isNotEmpty) {
            result.add(remainder);
          }
        }
      } else {
        result.add(sr);
      }
    }
    return result;
  }

  // =========================================================================
  // УНИФИЦИРОВАННЫЙ РАЗБОР СТРОК ТАБЛИЦЫ ДЛЯ КИРИЛЛИЦЫ
  // =========================================================================
  InvoiceDocument _parseUnifiedLines(List<String> rawUnifiedRows, List<String> imagePaths) {
    // 0. Предварительная нормализация: разъединяем склеенные в одну строку товары
    final List<String> unifiedRows = [];
    for (var r in rawUnifiedRows) {
      unifiedRows.addAll(_splitGluedRow(r));
    }

    final List<InvoiceItem> items = [];
    double detectedTotal = 0.0;
    String detectedSupplier = 'Поставщик';
    String detectedInvoiceNum = 'б/н';
    DateTime detectedDate = DateTime.now();

    final headerStopWords = [
      'инн', 'кпп', 'р/с', 'расчетный', 'бик', 'банк', 'огрн', 'мфо', 'корр', 
      'адрес', 'тел.', 'телефон', 'факс', 'email', 'www.', 'сайт',
      'поставщик', 'покупатель', 'грузополучатель', 'грузоотправитель', 
      'водитель', 'экспедитор', 'доверенность', 'страница', 'стр.'
    ];

    final footerKeywords = [
      'всего к оплате', 'всего:', 'всего наименований', 'всего наиме', 'сумма к оплате',
      'отпустил', 'получил', 'принял', 'сдал', 'супорид', 'қабул',
      'бухгалтер', 'подпись', 'печать', 'м.п.', 'mtoro', 'в том числе ндс',
      'вcero', 'bcero'
    ];

    final tableHeaderKeywords = [
      'наименование', 'товар', 'номи мол', 'номгӯи', 'кол-во', 'количество',
      'миқдор', 'цена', 'нарх', 'сумма', 'маблағ', 'ед.изм', 'ед. изм', '№ п/п',
      'haumehoba', 'haumeho', 'tovar', 'tobap', 'kol-vo', 'kolichestvo', 'cena', 
      'leha', 'ueha', 'summa', 'cymma', 'sum', 'somoni', 'narx', 'miqdor', 'kod', 'код', 'арт'
    ];

    int tableStartIndex = 0;
    int tableEndIndex = unifiedRows.length;

    // 1. Поиск начала таблицы (строка заголовков)
    for (int i = 0; i < unifiedRows.length; i++) {
      final lower = unifiedRows[i].toLowerCase();
      int headerHits = 0;
      for (var keyword in tableHeaderKeywords) {
        if (lower.contains(keyword)) headerHits++;
      }
      if (headerHits >= 2 || (headerHits >= 1 && (lower.contains('цена') || lower.contains('нарх') || lower.contains('кол-во') || lower.contains('миқдор') || lower.contains('cena') || lower.contains('kol-vo')))) {
        tableStartIndex = i + 1;
        break;
      }
    }

    // 2. Поиск конца таблицы (строка Итого / Всего / Ҳамагӣ)
    for (int i = tableStartIndex; i < unifiedRows.length; i++) {
      final lower = unifiedRows[i].toLowerCase().trim();
      // Никогда не считаем подвалом вторую строку шапки таблицы
      if (lower.contains('наименован') ||
          lower.contains('haumehoba') ||
          lower.contains('кол-во') ||
          lower.contains('количество') ||
          lower.contains('ед.изм') ||
          lower.contains('ед. изм') ||
          lower.contains('цена')) {
        continue;
      }

      bool isFooter = false;
      for (var footerKey in footerKeywords) {
        if (lower.contains(footerKey)) {
          isFooter = true;
          break;
        }
      }
      if (!isFooter &&
          RegExp(r'^(?:итого|всего|ҳамагӣ|ҷамъ)(?:\s|:|\t|$)', caseSensitive: false).hasMatch(lower)) {
        isFooter = true;
      }

      if (isFooter) {
        // Нормализация разделителей тысяч в строке итогов: "37 516.18" -> "37516.18"
        final cleanRow = unifiedRows[i].replaceAllMapped(RegExp(r'(\d)\s+(\d{3})'), (m) => '${m[1]}${m[2]}');
        final totalMatch = RegExp(r'([0-9]+(?:[\.,][0-9]{1,2})?)\s*(?:tjs|сомони|руб)?$', caseSensitive: false).firstMatch(cleanRow);
        if (totalMatch != null) {
          final val = double.tryParse(totalMatch.group(1)!.replaceAll(',', '.')) ?? 0.0;
          if (val > 0 && val < 5000000) {
            detectedTotal = val;
          }
        }
        tableEndIndex = i;
        break;
      }
    }

    // 3. Извлечение метаданных документа (поставщик, номер, дата)
    for (var row in unifiedRows) {
      final lower = row.toLowerCase();
      if (lower.contains('поставщик') || lower.contains('чдмм') || lower.contains('ооо') || lower.contains('фурӯшанда') || lower.contains('noctabwuk') || lower.contains('noctab') || lower.contains('postavshik') || lower.contains('4dmm') || lower.contains('ooo')) {
        final cleaned = row.replaceAll(RegExp(r'^(поставщик|чдмм|ооо|ooo|фурӯшанда|noctabwuk|noctab|postavshik|4dmm)[:\s]+', caseSensitive: false), '').trim();
        if (cleaned.length > 2 && detectedSupplier == 'Поставщик') {
          detectedSupplier = CyrillicDecoder.decode(cleaned);
        }
      }
      if (lower.contains('накладная') || lower.contains('чек') || row.contains('№') || lower.contains('naklad') || lower.contains('no.')) {
        final numMatch = RegExp(r'(?:№|no\.?|n\s*)\s*([0-9a-zA-Z\-_/]+)', caseSensitive: false).firstMatch(row);
        if (numMatch != null && detectedInvoiceNum == 'б/н') {
          detectedInvoiceNum = numMatch.group(1)!;
        }
      }
    }

    // 4. Функция извлечения товаров из любого диапазона строк (с поддержкой двухстрочных названий)
    List<InvoiceItem> extractItemsFromRange(int start, int end) {
      final List<InvoiceItem> result = [];
      String pendingNamePrefix = '';

      void handleOrphanNameLine(String rawLine) {
        var cleaned = rawLine
            .replaceAll(RegExp(r'^[0-9]{1,3}[\.\)\s\-]+\s*'), '')
            .replaceAll(RegExp(r'^[\|\:\;\,\.\-\_\t]+'), '')
            .trim();
        if (cleaned.length < 2) return;
        final decoded = CyrillicDecoder.decode(cleaned);
        final textPart = decoded.isNotEmpty ? decoded : cleaned;

        final bool startsWithRowNumber = RegExp(r'^\s*[0-9]{1,2}[\.\)\s\t]+[A-Za-zА-Яа-яЁё]').hasMatch(rawLine);
        final bool prevEndsWithIncompleteWord = result.isNotEmpty &&
            RegExp(
              r'(?:\b(?:с|со|в|во|из|для|и|на|по|от|к|у|без|под|над|при)|\d+\s*(?:гр|г|мл|л|кг)\s*[\/xх×\*])\s*$',
              caseSensitive: false,
            ).hasMatch(result.last.rawName);
        final bool looksLikePackOrSuffix = RegExp(
          r'^(?:[0-9]+(?:[\.,][0-9]+)?\s*(?:л|мл|гр|г|кг|шт)\b|(?:х|x|×|\*|\/)\s*\d+|шт\.?\b|уп\.?\b|мякотью\b|шашлык\b|шоколад|подсолнеч|осветлен)',
          caseSensitive: false,
        ).hasMatch(textPart);

        if (!startsWithRowNumber && result.isNotEmpty && (prevEndsWithIncompleteWord || looksLikePackOrSuffix) && pendingNamePrefix.isEmpty) {
          if (!result.last.rawName.toLowerCase().contains(textPart.toLowerCase())) {
            result.last.rawName = '${result.last.rawName} $textPart'.replaceAll(RegExp(r'\s+'), ' ').trim();
          }
        } else {
          pendingNamePrefix = pendingNamePrefix.isEmpty ? textPart : '$pendingNamePrefix $textPart';
        }
      }

      for (int i = start; i < end; i++) {
        var row = unifiedRows[i];
        final lower = row.toLowerCase();

        // Пропускаем строки, состоящие исключительно из одиночного артикула в скобках: "(AB166)"
        if (RegExp(r'^\s*\([A-Za-zА-Яа-я0-9\-_]+\)\s*$').hasMatch(row)) {
          if (result.isNotEmpty && !result.last.rawName.contains(row.trim())) {
            result.last.rawName = '${result.last.rawName} ${row.trim()}';
          }
          continue;
        }

        // Исключаем стоп-строки подвала и мусор
        bool isNoise = false;
        for (var stop in headerStopWords) {
          if (lower.contains(stop)) {
            isNoise = true;
            break;
          }
        }
        for (var footer in footerKeywords) {
          if (lower.contains(footer)) {
            isNoise = true;
            break;
          }
        }
        if (RegExp(r'^\s*(?:итого|всего|ҳамагӣ|ҷамъ)(?:\s|:|\t|$)', caseSensitive: false).hasMatch(lower)) {
          isNoise = true;
        }
        for (var th in tableHeaderKeywords) {
          if (lower.contains(th) && !lower.contains('сомони') && !lower.contains('tjs')) {
            if (lower.contains('наименование') || lower.contains('ед.изм') || lower.contains('№ п/п') || lower.contains('haumehoba')) {
              isNoise = true;
              break;
            }
          }
        }
        if (isNoise || lower.contains('mtoro') || lower.contains('wt.')) continue;

        if (lower.startsWith('накладная') || lower.startsWith('счет-фактура') || lower.startsWith('товарный чек') || lower.startsWith('расходная') || lower.startsWith('приходная')) {
          continue;
        }

        if (!RegExp(r'[a-zA-Zа-яА-ЯёЁғқӣӯҳҷҒҚӢӮҲҶ]{2,}').hasMatch(row)) {
          continue;
        }

        // Безопасная нормализация разделителей тысяч: "27 326,20" -> "27326,20"
        row = row.replaceAllMapped(RegExp(r'\b(\d{2,3}) (\d{3}[\.,]\d{2})\b'), (m) => '${m[1]}${m[2]}');

        final allMatches = RegExp(r'\b([0-9]+(?:[\.,][0-9]+)?)\s*(%)?').allMatches(row).toList();
        if (allMatches.isEmpty) {
          handleOrphanNameLine(row);
          continue;
        }

        final colMatches = _extractTrailingColumnMatches(row, allMatches);
        if (colMatches.isEmpty) {
          handleOrphanNameLine(row);
          continue;
        }

        final List<double> colNums = colMatches
            .map((m) => double.tryParse(m.group(1)!.replaceAll(',', '.')) ?? 0.0)
            .toList();
        final List<bool> colIsPct = colMatches
            .map((m) => (m.group(2) ?? '').isNotEmpty)
            .toList();

        // Поиск явного количества с единицей измерения ТОЛЬКО в числовых колонках справа
        double? explicitQty;
        final tailPart = row.substring(colMatches.first.start);
        final unitMatch = RegExp(r'\b(\d+(?:[\.,]\d+)?)\s*(шт|штук|кг|л|литр|дона|д-на)\b', caseSensitive: false).firstMatch(tailPart);
        if (unitMatch != null) {
          explicitQty = double.tryParse(unitMatch.group(1)!.replaceAll(',', '.'));
        }

        final String afterLastNum = row.substring(colMatches.last.end);
        final bool endsWithQtyUnitOnly = RegExp(
          r'^\s*(?:шт|штук|дона|д-на|уп|упак|упаковка|кор|коробка|блок|ящ|пач)\.?[\s\|\-\—]*$',
          caseSensitive: false,
        ).hasMatch(afterLastNum);

        _SolvedRowMath solved;
        if (colMatches.length == 1) {
          // Строка бонусного/скидочного товара без цены (указано только количество в конце строки)
          final singleQty = colNums[0];
          if (singleQty <= 0 || singleQty > 500 || colIsPct[0]) {
            handleOrphanNameLine(row);
            continue;
          }
          solved = _SolvedRowMath(0, singleQty, 0.0, 0.0);
        } else if (endsWithQtyUnitOnly && colMatches.length <= 3) {
          // Строка без цены вида: "Товар   1 упаковка   6 шт" или "Товар   6 шт"
          final bonusQty = explicitQty ?? colNums.last;
          if (bonusQty <= 0 || bonusQty > 1000) continue;
          solved = _SolvedRowMath(0, bonusQty, 0.0, 0.0);
        } else {
          solved = _solveColumnsWithDiscount(colNums, colIsPct, explicitQty: explicitQty);
        }

        final int firstNumIndex = colMatches[solved.usedStartIndex].start;
        var rawName = row.substring(0, firstNumIndex).trim();

        rawName = rawName.replaceAll(RegExp(r'^[0-9]+[\.\)\s\-]+\s*'), '').trim();
        rawName = rawName.replaceAll(RegExp(r'^[\|\:\;\,\.\-\_]+'), '').trim();
        // Убираем случайно оставшиеся в конце названия служебные слова колонки упаковки/штук
        rawName = rawName
            .replaceAll(
              RegExp(
                r'[\s,\-\|]+(?:упаковка|упак|уп|коробка|кор|ящ|блок|штук|шт|дона|цена|скидка)\.?$',
                caseSensitive: false,
              ),
              '',
            )
            .trim();

        // Автокоррекция частых ошибок латинского сканера ML Kit
        rawName = rawName.replaceAll(RegExp(r'\bpMHTep\b', caseSensitive: false), 'Принтер')
            .replaceAll(RegExp(r'\bCcaHep\b', caseSensitive: false), 'Сканер')
            .replaceAll(RegExp(r'\bCkaHep\b', caseSensitive: false), 'Сканер')
            .replaceAll(RegExp(r'\bHFP\b', caseSensitive: false), 'HP');

        if (pendingNamePrefix.isNotEmpty) {
          rawName = '$pendingNamePrefix $rawName'.replaceAll(RegExp(r'\s+'), ' ').trim();
          pendingNamePrefix = '';
        }

        if (rawName.length < 2 || lower.startsWith('тел') || lower.startsWith('инн') || lower.startsWith('р/с') || rawName.toLowerCase().startsWith('дата') || rawName.toLowerCase().startsWith('время')) {
          continue;
        }

        final double qty = solved.qty;
        final double price = solved.buyPrice;
        final double total = solved.totalPrice;

        // Интеллектуальное декодирование псевдо-латиницы в человеческий русский язык и срез артикулов
        final decodedName = CyrillicDecoder.decode(rawName);
        final cleanItemName = decodedName.isNotEmpty ? decodedName : rawName;

        if (price > 0.05 && price < 500000.0 && total > 0.05 && total < 5000000.0 && qty > 0.001 && qty < 100000.0) {
          result.add(InvoiceItem(
            id: 'item_${DateTime.now().millisecondsSinceEpoch}_${result.length}',
            rawName: cleanItemName,
            quantity: qty,
            buyPrice: price,
            totalPrice: total > 0 ? total : double.parse((qty * price).toStringAsFixed(2)),
          ));
        } else if (price == 0.0 && total == 0.0 && qty > 0.001 && qty <= 1000.0) {
          // Бонусный / скидочный товар без цены (в конце списка) — будет объединён с основным товаром выше
          result.add(InvoiceItem(
            id: 'item_bonus_${DateTime.now().millisecondsSinceEpoch}_${result.length}',
            rawName: cleanItemName,
            quantity: qty,
            buyPrice: 0.0,
            totalPrice: 0.0,
          ));
        }
      }
      return result;
    }

    // ЭТАП 1: Разбор внутри обнаруженных границ таблицы + проверка полного диапазона,
    // чтобы ложное срабатывание стоп-слова никогда не обрезало товары
    final List<InvoiceItem> boundedItems = tableStartIndex < tableEndIndex
        ? extractItemsFromRange(tableStartIndex, tableEndIndex)
        : [];
    final List<InvoiceItem> fullFromStartItems = tableStartIndex < unifiedRows.length
        ? extractItemsFromRange(tableStartIndex, unifiedRows.length)
        : [];

    if (fullFromStartItems.length > boundedItems.length) {
      items.addAll(fullFromStartItems);
    } else {
      items.addAll(boundedItems);
    }

    // ЭТАП 2: Fallback если по заголовкам ничего не найдено
    if (items.isEmpty) {
      items.addAll(extractItemsFromRange(0, unifiedRows.length));
    }

    // Объединение бесплатных (бонусных/скидочных) товаров без цены с основными товарами сверху
    _mergeBonusItemsIntoMainItems(items);

    final double computedTotal = items.fold<double>(0.0, (s, i) => s + i.totalPrice);
    final double finalTotal = (detectedTotal > 0 && computedTotal > 0 && (detectedTotal - computedTotal).abs() / computedTotal < 0.25)
        ? detectedTotal
        : computedTotal;

    return InvoiceDocument(
      id: 'doc_${DateTime.now().millisecondsSinceEpoch}',
      storeId: ApiService().currentStoreId > 0 ? ApiService().currentStoreId : 1,
      accountUsername: ApiService().currentUsername.isNotEmpty ? ApiService().currentUsername : null,
      supplierName: detectedSupplier,
      invoiceNumber: '',
      incomingNumber: detectedInvoiceNum,
      invoiceDate: sanitizeOcrInvoiceDate(detectedDate),
      totalAmount: finalTotal,
      items: items,
      pagePhotos: imagePaths,
    );
  }

  /// Находит товары без цены (выданные в качестве скидки/бонуса/акции, обычно в конце списка),
  /// прибавляет их количество к тому же товару сверху и пересчитывает цену покупки:
  /// buyPrice = totalPrice / (paidQty + bonusQty).
  void _mergeBonusItemsIntoMainItems(List<InvoiceItem> items) {
    if (items.isEmpty) return;

    String normName(String s) {
      return s
          .toLowerCase()
          .replaceAll('ё', 'е')
          .replaceAll(
            RegExp(
              r'\b(?:бонус|акция|скидка|в\s+скидку|подарок|бесплатно|промо|шт|уп|упак|упаковка|кор|дона)\b',
              caseSensitive: false,
            ),
            ' ',
          )
          .replaceAllMapped(RegExp(r'(\d),(\d)'), (m) => '${m[1]}.${m[2]}')
          .replaceAll(RegExp(r'[^a-zA-Zа-яА-Я0-9ғқӣӯҳҷ\.]+'), ' ')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
    }

    Set<String> extractNumbers(String s) {
      return RegExp(r'\b\d+(?:\.\d+)?\b')
          .allMatches(s)
          .map((m) => m.group(0)!)
          .toSet();
    }

    double calcSimilarity(String a, String b) {
      final na = normName(a);
      final nb = normName(b);
      if (na.isEmpty || nb.isEmpty) return 0.0;
      if (na == nb) return 1.0;

      final numsA = extractNumbers(na);
      final numsB = extractNumbers(nb);
      double numBonus = 0.0;
      if (numsA.isNotEmpty && numsB.isNotEmpty) {
        final commonNums = numsA.intersection(numsB);
        if (commonNums.isNotEmpty) {
          numBonus = 0.15;
        } else {
          // Если в обоих названиях указана разная граммовка/литраж (например 140г vs 70г) — штрафуем
          numBonus = -0.35;
        }
      }

      if (na.length >= 4 && nb.length >= 4 && (na.contains(nb) || nb.contains(na))) {
        return (0.90 + numBonus).clamp(0.0, 1.0);
      }

      final wordsA = na.split(' ').where((w) => w.length >= 2).toSet();
      final wordsB = nb.split(' ').where((w) => w.length >= 2).toSet();
      double wordSim = 0.0;
      if (wordsA.isNotEmpty && wordsB.isNotEmpty) {
        final inter = wordsA.intersection(wordsB).length;
        wordSim = (2.0 * inter) / (wordsA.length + wordsB.length);
      }

      Set<String> trigrams(String str) {
        final sPad = '  $str  ';
        final res = <String>{};
        for (int i = 0; i <= sPad.length - 3; i++) {
          res.add(sPad.substring(i, i + 3));
        }
        return res;
      }

      final triA = trigrams(na);
      final triB = trigrams(nb);
      final triInter = triA.intersection(triB).length;
      final triSim = (triA.isEmpty || triB.isEmpty)
          ? 0.0
          : (2.0 * triInter) / (triA.length + triB.length);

      return (0.55 * triSim + 0.45 * wordSim + numBonus).clamp(0.0, 1.0);
    }

    final List<InvoiceItem> paidItems = items
        .where((it) => it.buyPrice > 0.001 && it.totalPrice > 0.001 && it.quantity > 0)
        .toList();
    final List<InvoiceItem> bonusItems = items
        .where((it) => (it.buyPrice <= 0.001 || it.totalPrice <= 0.001) && it.quantity > 0)
        .toList();

    if (bonusItems.isEmpty) return;

    for (final bonus in bonusItems) {
      InvoiceItem? bestMatch;
      double bestScore = 0.0;

      for (final paid in paidItems) {
        final score = calcSimilarity(bonus.rawName, paid.rawName);
        if (score > bestScore) {
          bestScore = score;
          bestMatch = paid;
        }
      }

      if (bestMatch != null && bestScore >= 0.50) {
        final double newQty = double.parse((bestMatch.quantity + bonus.quantity).toStringAsFixed(3));
        if (newQty > 0) {
          bestMatch.quantity = newQty;
          // Итоговая сумма данного товара делится на общее количество с учётом бонусных (скидочных) товаров
          bestMatch.buyPrice = double.parse((bestMatch.totalPrice / newQty).toStringAsFixed(2));
        }
      }
    }

    // Удаляем бонусные строки без цены из отдельного списка (они уже добавлены к основным товарам выше)
    items.removeWhere((it) => it.buyPrice <= 0.001 || it.totalPrice <= 0.001);
  }

  /// Выделяет все числовые колонки справа от наименования товара (до 8 колонок: Упаковка, Кол-во, Цена, Сумма без скидки, Скидка %, Цена со скидкой, Итого),
  /// не захватывая числа фасовки внутри названия (например: "200 гр/18 шт", "140г х 19", "250 гр х 20 шт").
  List<RegExpMatch> _extractTrailingColumnMatches(String row, List<RegExpMatch> allMatches) {
    if (allMatches.isEmpty) return [];

    final last = allMatches.last;
    final String beforeLast = row.substring(0, last.start);
    final String afterLast = row.substring(last.end);

    // Если перед последним числом вообще нет букв или это вес/фасовка в самом конце оборванного названия -> пусто
    if (!RegExp(r'[a-zA-Zа-яА-ЯёЁғқӣӯҳҷҒҚӢӮҲҶ]{2,}').hasMatch(beforeLast)) {
      return [];
    }
    if (RegExp(r'^\s*(?:гр|г|мл|мг|см|мм)(?:\b|[^а-яА-Яa-zA-Z])', caseSensitive: false).hasMatch(afterLast)) {
      return [];
    }
    if (RegExp(r'(?:[\/\*×xхX\-№#]|\bпо)\s*$', caseSensitive: false).hasMatch(beforeLast)) {
      return [];
    }

    final List<RegExpMatch> selected = [last];

    for (int k = allMatches.length - 2; k >= 0; k--) {
      if (selected.length >= 8) break;

      final curr = allMatches[k];
      final next = allMatches[k + 1];
      final String before = row.substring(0, curr.start);
      final String between = row.substring(curr.end, next.start);

      // 1. Если слева от числа вообще нет букв (например "1", "2" — порядковый номер строки в начале) -> стоп!
      if (!RegExp(r'[a-zA-Zа-яА-ЯёЁғқӣӯҳҷҒҚӢӮҲҶ]{2,}').hasMatch(before)) {
        break;
      }

      // 2. Если сразу после числа идёт вес/объём/размер фасовки ("200 гр", "140г", "250 мл") -> это часть названия товара!
      if (RegExp(r'^\s*(?:гр|г|мл|мг|см|мм)(?:\b|[^а-яА-Яa-zA-Z])', caseSensitive: false).hasMatch(between)) {
        break;
      }

      // 2б. Если после числа идёт "л" / "литр" / "кг", а справа уже есть >= 3 числовых колонок (например "Кола 1.5 л | 1 упак | 6 шт | 5.00 | 30.00") -> это объём/вес в названии!
      if (selected.length >= 3 &&
          RegExp(r'^\s*(?:л|литр|кг)(?:\b|[^а-яА-Яa-zA-Z])', caseSensitive: false).hasMatch(between)) {
        break;
      }

      // 3. Если между этим числом и следующим есть знак дроби или умножения фасовки ("/", "х", "x", "*") -> это фасовка ("200 гр/18", "140г х 19")!
      if (RegExp(r'[\/\*×xхX]').hasMatch(between)) {
        break;
      }

      // 4. Если между числами есть обычный текст (кроме допустимых единиц измерения, упаковки, скидки и валют колонок) -> стоп!
      final cleanedBetween = between
          .replaceAll(
            RegExp(
              r'\b(?:упаковка|упак|уп|коробка|кор|ящик|ящ|мест|блок|бл|пачка|пач|штук|шт|кг|л|литр|дона|д-на|компл|цена|скидка|со\s+скидкой|итого|сумма|всего|tjs|сом|сомони|руб|р|usd|wt|wт)\b',
              caseSensitive: false,
            ),
            '',
          )
          .replaceAll(RegExp(r'[\s\t\|,.;:\-\(\)%]+'), '');
      if (cleanedBetween.isNotEmpty) {
        break;
      }

      // 5. Если непосредственно перед числом стоит знак фасовки ("/18 шт", "х 20 шт", "x 19", "-10") -> это фасовка внутри названия!
      if (RegExp(r'(?:[\/\*×xхX\-№#]|\bпо)\s*$', caseSensitive: false).hasMatch(before)) {
        break;
      }

      selected.insert(0, curr);
    }

    return selected;
  }

  /// Математический решатель колонок строки накладной с поддержкой:
  /// - столбца Упаковки (например: 1 упаковка, 6 шт, цена 5 сомони, скидка 5%, цена со скидкой 4.75, итого 28.50)
  /// - скидок (% и суммовых)
  /// - бонусных/скидочных строк с нулевой ценой
  /// Возвращает:
  /// - usedStartIndex: с какого индекса в colNums начинаются реальные колонки таблицы (включая столбец упаковки, чтобы он не попадал в название)
  /// - qty: количество в штуках/базовых единицах
  /// - buyPrice: цена за 1 ед. С УЧЁТОМ СКИДКИ (если скидка есть)
  /// - totalPrice: итоговая сумма по строке С УЧЁТОМ СКИДКИ
  _SolvedRowMath _solveColumnsWithDiscount(
    List<double> nums,
    List<bool> isPct, {
    double? explicitQty,
  }) {
    bool eq(double a, double b, [double rel = 0.025, double abs = 0.65]) {
      return (a - b).abs() <= (b.abs() * rel + abs);
    }

    double r2(double v) => double.parse(v.toStringAsFixed(2));

    // Решает колонки [Кол-во, Цена, ...] без ведущего столбца Упаковки
    _SolvedRowMath? tryCoreColumns(int startIdx, List<double> m, List<bool> mp) {
      final int len = m.length;
      if (len < 2) return null;

      // Бонусные строки с нулевой ценой и суммой: [Кол-во, 0, 0] или [Кол-во, Цена, 100%, 0]
      if (!mp[0] && m[0] > 0 && m[0] <= 1000 && m.last == 0.0 && !mp.last) {
        if ((len == 2 && m[1] == 0.0) ||
            (len == 3 && m[1] == 0.0 && m[2] == 0.0) ||
            (len >= 3 && m.any((v) => v == 100.0)) ||
            (len >= 4 && m[len - 2] == 0.0)) {
          return _SolvedRowMath(startIdx, m[0], 0.0, 0.0);
        }
      }

      // --- 6 И БОЛЕЕ КОЛОНОК: [Кол-во, Цена_без_скидки, Сумма_без_скидки, Скидка%, Цена_со_скидкой, Итого_со_скидкой] ---
      if (len >= 6) {
        final double q = m[0];
        final double lastVal = m[len - 1];
        if (!mp[0] && q > 0 && lastVal > 0 && !mp[len - 1]) {
          // Проверяем [Кол-во, ..., Цена_со_скидкой, Итого_со_скидкой]
          final double prevVal = m[len - 2];
          if (!mp[len - 2] && prevVal > 0 && eq(q * prevVal, lastVal)) {
            return _SolvedRowMath(startIdx, q, r2(lastVal / q), r2(lastVal));
          }
          // Проверяем [Кол-во, Цена, Сумма_без_скидки, Скидка%, ..., Итого_со_скидкой]
          if (!mp[1] && m[1] > 0 && m[2] > 0 && eq(q * m[1], m[2]) && lastVal <= m[2] * 1.01 && lastVal >= m[2] * 0.35) {
            return _SolvedRowMath(startIdx, q, r2(lastVal / q), r2(lastVal));
          }
        }
      }

      // --- 5 КОЛОНОК ---
      if (len == 5) {
        final double q = m[0];
        // Вариант 5A: [Кол-во, Цена_без_скидки, Скидка%, Цена_со_скидкой, Итого_со_скидкой]
        // Пример: 6 шт | 5.00 | 5% | 4.75 | 28.50
        if (!mp[0] && q > 0 && m[3] > 0 && m[4] > 0 && !mp[3] && !mp[4] && eq(q * m[3], m[4])) {
          return _SolvedRowMath(startIdx, q, r2(m[4] / q), r2(m[4]));
        }
        if (!mp[0] && q > 0 && m[1] > 0 && m[2] >= 0 && m[2] < 100 && m[4] > 0 && !mp[4]) {
          final expectedDiscTotal = q * m[1] * (1.0 - m[2] / 100.0);
          if (eq(expectedDiscTotal, m[4])) {
            return _SolvedRowMath(startIdx, q, r2(m[4] / q), r2(m[4]));
          }
        }

        // Вариант 5B: [Кол-во, Цена, Сумма_без_скидки, Скидка(% или сумма), Сумма_со_скидкой]
        if (!mp[0] && !mp[1] && q > 0 && m[1] > 0 && m[2] > 0 && eq(q * m[1], m[2])) {
          final lastVal = m[4];
          if (!mp[4] && lastVal > 0 && lastVal <= m[2] * 1.01 && lastVal >= m[2] * 0.35) {
            return _SolvedRowMath(startIdx, q, r2(lastVal / q), r2(lastVal));
          } else if (m[3] > 0 && m[3] < 100) {
            final discTotal = r2(m[2] * (1.0 - m[3] / 100.0));
            return _SolvedRowMath(startIdx, q, r2(discTotal / q), discTotal);
          }
          return _SolvedRowMath(startIdx, q, r2(m[1]), r2(m[2]));
        }
      }

      // --- 4 КОЛОНКИ: [m0, m1, m2, m3] ---
      if (len == 4) {
        final double q = m[0];
        // Вариант 4A: [Кол-во, Цена, Скидка %, Сумма со скидкой]
        // Пример: 6 | 5.00 | 5% | 28.50  или  8 | 60.00 | 7.5% | 444.00
        if (!mp[0] && !mp[1] && !mp[3] && q > 0 && m[1] > 0 && m[2] >= 0 && m[2] < 100 && m[3] > 0) {
          final expectedDiscTotal = q * m[1] * (1.0 - m[2] / 100.0);
          if (eq(expectedDiscTotal, m[3])) {
            return _SolvedRowMath(startIdx, q, r2(m[3] / q), r2(m[3]));
          }
        }

        // Вариант 4B: [Кол-во, Скидка %, Цена, Сумма со скидкой]
        if (!mp[0] && !mp[2] && !mp[3] && q > 0 && m[2] > 0 && m[1] >= 0 && m[1] < 100 && m[3] > 0) {
          final expectedDiscTotal = q * m[2] * (1.0 - m[1] / 100.0);
          if (eq(expectedDiscTotal, m[3])) {
            return _SolvedRowMath(startIdx, q, r2(m[3] / q), r2(m[3]));
          }
        }

        // Вариант 4C: [Кол-во, Цена без скидки, Цена со скидкой, Сумма со скидкой]
        // Пример: 6 | 5.00 | 4.75 | 28.50
        if (!mp[0] && !mp[2] && !mp[3] && q > 0 && m[2] > 0 && m[2] <= m[1] * 1.01 && m[3] > 0 && eq(q * m[2], m[3])) {
          return _SolvedRowMath(startIdx, q, r2(m[3] / q), r2(m[3]));
        }

        // Вариант 4D: [Кол-во, Цена, Сумма скидки, Сумма со скидкой]
        if (!mp[0] && !mp[1] && !mp[3] && q > 0 && m[1] > 0 && m[2] >= 0 && m[3] > 0 && m[2] < q * m[1]) {
          if (eq(q * m[1] - m[2], m[3])) {
            return _SolvedRowMath(startIdx, q, r2(m[3] / q), r2(m[3]));
          }
        }

        // Вариант 4E: [Кол-во, Цена, Сумма без скидки, Скидка (0, % или Сумма со скидкой)]
        if (!mp[0] && !mp[1] && !mp[2] && q > 0 && m[1] > 0 && m[2] > 0 && eq(q * m[1], m[2])) {
          if (m[3] == 0) {
            return _SolvedRowMath(startIdx, q, r2(m[1]), r2(m[2]));
          } else if (mp[3] || (m[3] > 0 && m[3] <= 50 && m[3] < m[2] * 0.5)) {
            final discTotal = r2(m[2] * (1.0 - m[3] / 100.0));
            return _SolvedRowMath(startIdx, q, r2(discTotal / q), discTotal);
          } else if (m[3] > 0 && m[3] <= m[2] && m[3] >= m[2] * 0.45) {
            return _SolvedRowMath(startIdx, q, r2(m[3] / q), r2(m[3]));
          }
        }

        // Вариант 4F: [Кол-во, Сумма без скидки, Скидка (% или сумма), Сумма со скидкой] (когда колонка Цены пропущена OCR)
        // Пример: 17 | 102.00 | 0 | 102.00  или  17 | 102.00 | 5% | 96.90 -> Итого = 102.00 (96.90), Цена = Итого / 17 = 6.00 (5.70)
        if (!mp[0] && !mp[1] && !mp[3] && q > 0 && m[1] > q && m[3] > 0 && m[3] <= m[1] * 1.01 && m[3] >= m[1] * 0.40) {
          if (m[2] >= 0 && m[2] < 100 && eq(m[1] * (1.0 - m[2] / 100.0), m[3])) {
            return _SolvedRowMath(startIdx, q, r2(m[3] / q), r2(m[3]));
          }
          if (!mp[2] && m[2] >= 0 && m[2] < m[1] && eq(m[1] - m[2], m[3])) {
            return _SolvedRowMath(startIdx, q, r2(m[3] / q), r2(m[3]));
          }
        }

        // Вариант 4G: [Кол-во, Цена, Скидка %, Цена со скидкой] (только когда m[1] и m[3] — малые цены за штуку, и m[2] > 0)
        if (!mp[0] && !mp[1] && !mp[3] && q > 0 && m[1] > 0 && m[2] > 0 && m[2] < 50 && m[3] > 0 && m[3] < m[1]) {
          final expectedDiscPrice = m[1] * (1.0 - m[2] / 100.0);
          if (eq(expectedDiscPrice, m[3], 0.015, 0.05) && (m[1] <= q * 2 || mp[2])) {
            final discPrice = r2(m[3]);
            return _SolvedRowMath(startIdx, q, discPrice, r2(q * discPrice));
          }
        }
      }

      // --- 3 КОЛОНКИ: [m0, m1, m2] ---
      if (len == 3) {
        final double q = m[0];
        if (!mp[0] && !mp[1] && !mp[2] && q > 0 && m[1] > 0 && m[2] >= 0) {
          // Вариант 3A: Стандартный [Кол-во, Цена, Сумма]
          if (m[2] > 0 && eq(q * m[1], m[2])) {
            return _SolvedRowMath(startIdx, q, r2(m[1]), r2(m[2]));
          }
          // Вариант 3B: [Кол-во, Сумма, Цена]
          if (m[2] > 0 && eq(q * m[2], m[1])) {
            return _SolvedRowMath(startIdx, q, r2(m[2]), r2(m[1]));
          }
          // Вариант 3C: [Кол-во, Сумма без скидки, Сумма со скидкой] (когда колонка Цены пропущена OCR, например: 17 | 102.00 | 102.00 или 17 | 102.00 | 96.90)
          if (m[1] > q && m[2] > 0 && m[2] <= m[1] * 1.01 && m[2] >= m[1] * 0.45) {
            return _SolvedRowMath(startIdx, q, r2(m[2] / q), r2(m[2]));
          }
          // Вариант 3D: [Кол-во, Сумма без скидки, Скидка 0 или %] (например: 17 | 102.00 | 0)
          if (m[1] > q && m[2] >= 0 && m[2] <= 35 && m[2] < m[1] * 0.4) {
            final discTotal = r2(m[1] * (1.0 - m[2] / 100.0));
            return _SolvedRowMath(startIdx, q, r2(discTotal / q), discTotal);
          }
          // Вариант 3E: [Кол-во, Цена без скидки, Сумма со скидкой]
          final undiscounted = q * m[1];
          if (m[2] > 0 && m[2] < undiscounted && m[2] >= undiscounted * 0.50 && q <= 2000) {
            return _SolvedRowMath(startIdx, q, r2(m[2] / q), r2(m[2]));
          }
        }
        // Вариант 3F: [Кол-во, Цена или Сумма, Скидка %] (со знаком %)
        if (!mp[0] && !mp[1] && mp[2] && q > 0 && m[1] > 0 && m[2] >= 0 && m[2] < 100) {
          if (m[1] > q * 2.5) {
            final discTotal = r2(m[1] * (1.0 - m[2] / 100.0));
            return _SolvedRowMath(startIdx, q, r2(discTotal / q), discTotal);
          }
          final discPrice = r2(m[1] * (1.0 - m[2] / 100.0));
          return _SolvedRowMath(startIdx, q, discPrice, r2(q * discPrice));
        }
      }

      return null;
    }

    _SolvedRowMath? tryExactSlice(int s) {
      final c = nums.sublist(s);
      final p = isPct.sublist(s);
      final int len = c.length;

      // 1. Сначала пробуем решить c[0..] как [Кол-во, Цена, ...]
      final direct = tryCoreColumns(s, c, p);
      if (direct != null) return direct;

      // 2. Если есть столбец УПАКОВКИ: c[0] = Кол-во упаковок (например: "1 упаковка, 6 шт, цена 5, скидка 5%, цена со скидкой 4.75, итого 28.50")
      // ВАЖНО: возвращаем usedStartIndex = s, чтобы число упаковок ("1") НЕ попадало в название товара!
      if (len >= 4 && !p[0] && c[0] >= 1 && c[0] <= 100 && c[0] == c[0].roundToDouble()) {
        // Случай Упак-А: c[1] уже содержит общее количество штук (например: 1 упак, 6 шт, 5.00, 5%, 4.75, 28.50)
        final packDirect = tryCoreColumns(s, c.sublist(1), p.sublist(1));
        if (packDirect != null) {
          return packDirect;
        }

        // Случай Упак-Б: c[0] = кол-во упаковок, c[1] = штук в 1 упаковке, а сумма посчитана за (c[0] * c[1]) штук
        if (!p[1] && c[1] >= 1 && c[1] <= 500) {
          final double totalPieces = c[0] * c[1];
          final List<double> multipliedCols = [totalPieces, ...c.sublist(2)];
          final List<bool> multipliedPct = [false, ...p.sublist(2)];
          final packMultiplied = tryCoreColumns(s, multipliedCols, multipliedPct);
          if (packMultiplied != null) {
            return packMultiplied;
          }
        }

        // Случай Упак-В: [Упак, Шт_в_упак, Всего_шт, Цена, ...] где c[0] * c[1] == c[2]
        if (len >= 5 && !p[1] && !p[2] && eq(c[0] * c[1], c[2], 0.01, 0.05)) {
          final packThree = tryCoreColumns(s, c.sublist(2), p.sublist(2));
          if (packThree != null) {
            return packThree;
          }
        }
      }

      return null;
    }

    // 1. Пробуем решить с самого первого найденного числа колонки (s = 0), затем со сдвигом
    for (int s = 0; s <= nums.length - 2; s++) {
      final solved = tryExactSlice(s);
      if (solved != null) {
        return solved;
      }
    }

    // 2. Если точного уравнения не нашлось (например, всего 2 числа или пропущена колонка цены):
    // КАТЕГОРИЧЕСКИ ЗАПРЕЩЕНО умножать количество на столбец суммы без скидки!
    final int s = nums.length > 3 ? nums.length - 3 : 0;
    final c = nums.sublist(s);
    if (c.length >= 3) {
      final n1 = c[0] > 0 ? c[0] : (explicitQty ?? 1.0);
      final n2 = c[1];
      final n3 = c[2];
      if (n1 > 0 && n3 > 0) {
        // n3 — итоговая сумма со скидкой, n1 — количество
        if (n3 >= n1) {
          return _SolvedRowMath(s, n1, r2(n3 / n1), r2(n3));
        }
      }
      if (n1 > 0 && n2 > n1) {
        return _SolvedRowMath(s, n1, r2(n2 / n1), r2(n2));
      }
    }

    // Для 2 чисел: [Кол-во, Сумма] (например 17 и 102.00 -> Цена = 102.00 / 17 = 6.00, Итого = 102.00)
    final int s2 = nums.length >= 2 ? nums.length - 2 : 0;
    final n1 = nums[s2];
    final n2 = nums[s2 + 1];
    if (n1 > 0 && n2 >= n1) {
      return _SolvedRowMath(s2, n1, r2(n2 / n1), r2(n2));
    }
    if (n1 > 0 && n2 > 0) {
      return _SolvedRowMath(s2, n1, r2(n2), r2(n1 * n2));
    }
    final pr = n1 > 0 ? n1 : 1.0;
    final tot = n2 > 0 ? n2 : pr;
    final q = pr > 0 ? r2(tot / pr) : 1.0;
    return _SolvedRowMath(s2, q > 0 ? q : 1.0, r2(pr), r2(tot));
  }

  // Офлайн-парсинг через локальный ML Kit
  Future<InvoiceDocument> _fallbackLocalParse(List<String> imagePaths) async {
    final List<String> unifiedRows = [];

    for (var path in imagePaths) {
      try {
        final inputImage = InputImage.fromFilePath(path);
        final recognizedText = await _mlKitRecognizer.processImage(inputImage);

        final List<_OcrLineBox> rawLines = [];
        for (var block in recognizedText.blocks) {
          for (var line in block.lines) {
            final t = line.text.trim();
            if (t.isNotEmpty) {
              final box = line.boundingBox;
              rawLines.add(_OcrLineBox(
                text: t,
                top: box.top.toDouble(),
                bottom: box.bottom.toDouble(),
                left: box.left.toDouble(),
                right: box.right.toDouble(),
              ));
            }
          }
        }

        // Сортируем блоки по вертикали (top), затем по горизонтали (left)
        rawLines.sort((a, b) {
          final topDiff = a.top.compareTo(b.top);
          return topDiff != 0 ? topDiff : a.left.compareTo(b.left);
        });

        // СТРОГАЯ ГРУППИРОВКА СТРОК ТАБЛИЦЫ:
        // 1. Горизонтальная исключительность: элементы одной строки находятся в разных колонках (не перекрываются по X).
        // 2. Вертикальное соответствие: элементы должны реально лежать в одной горизонтальной полосе таблицы (перекрытие по Y).
        // Это предотвращает объединение разных товаров в одну мега-строку!
        final List<List<_OcrLineBox>> rows = [];
        for (var line in rawLines) {
          List<_OcrLineBox>? bestRow;
          double bestOverlapY = 0.0;

          for (var row in rows) {
            // Проверка 1: нет ли горизонтального перекрытия с элементами строки (два товара в одной колонке)
            bool hasHorizontalOverlap = false;
            for (var existing in row) {
              final overlapX = (line.right < existing.right ? line.right : existing.right) -
                  (line.left > existing.left ? line.left : existing.left);
              final minW = line.width < existing.width ? line.width : existing.width;
              if (minW > 0 && (overlapX / minW) > 0.25) {
                hasHorizontalOverlap = true;
                break;
              }
            }
            if (hasHorizontalOverlap) continue;

            // Проверка 2: реальное вертикальное перекрытие строк таблицы
            final rowTop = row.map((b) => b.top).reduce((a, b) => a < b ? a : b);
            final rowBottom = row.map((b) => b.bottom).reduce((a, b) => a > b ? a : b);
            final overlapY = (line.bottom < rowBottom ? line.bottom : rowBottom) -
                (line.top > rowTop ? line.top : rowTop);
            final minH = line.height < (rowBottom - rowTop) ? line.height : (rowBottom - rowTop);

            if (minH > 0 && (overlapY / minH) >= 0.38) {
              if (overlapY > bestOverlapY) {
                bestOverlapY = overlapY;
                bestRow = row;
              }
            }
          }

          if (bestRow != null) {
            bestRow.add(line);
          } else {
            rows.add([line]);
          }
        }

        for (final List<_OcrLineBox> row in rows) {
          row.sort((_OcrLineBox a, _OcrLineBox b) => a.left.compareTo(b.left));
          final rowText = row.map((_OcrLineBox l) => l.text).join('\t').trim();
          if (rowText.length >= 2) {
            unifiedRows.add(rowText);
          }
        }
      } catch (e) {
        print('Offline ML Kit error: $e');
      }
    }

    return _parseUnifiedLines(unifiedRows, imagePaths);
  }

  String _cleanAndRepairJson(String text) {
    var cleaned = text.trim();
    if (cleaned.startsWith('```json')) {
      cleaned = cleaned.substring(7);
    }
    if (cleaned.startsWith('```')) {
      cleaned = cleaned.substring(3);
    }
    if (cleaned.endsWith('```')) {
      cleaned = cleaned.substring(0, cleaned.length - 3);
    }
    cleaned = cleaned.trim();

    // Если JSON закрыт корректно
    if (cleaned.endsWith('}')) {
      return cleaned;
    }

    // Если JSON оборвался на середине генерации из-за лимита токенов
    // Ищем последний полностью закрытый элемент массива товаров '}'
    final lastItemClose = cleaned.lastIndexOf('}');
    if (lastItemClose != -1) {
      final truncated = cleaned.substring(0, lastItemClose + 1);
      // Закрываем массив и корневой JSON-объект
      return '$truncated\n  ]\n}';
    }
    return cleaned;
  }

  void dispose() {
    _mlKitRecognizer.close();
  }
}

class _SolvedRowMath {
  final int usedStartIndex;
  final double qty;
  final double buyPrice;
  final double totalPrice;

  _SolvedRowMath(this.usedStartIndex, this.qty, this.buyPrice, this.totalPrice);
}

class _OcrLineBox {
  final String text;
  final double top;
  final double bottom;
  final double left;
  final double right;

  _OcrLineBox({
    required this.text,
    required this.top,
    required this.bottom,
    required this.left,
    required this.right,
  });

  double get height => (bottom - top).abs();
  double get width => (right - left).abs();
  double get centerY => top + height / 2;
}
