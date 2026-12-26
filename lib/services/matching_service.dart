import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/invoice_item.dart';
import '../models/invoice_document.dart';
import '../models/product.dart';
import '../utils/cyrillic_decoder.dart';
import 'api_service.dart';
import 'invoice_template_service.dart';

/// Единая фонетическая нормализация (русский + таджикский: ё=е, ый=ий, ғ=г, қ=к, ҳ=х, ӯ=у, ҷ=ч, ӣ=и)
/// Позволяет точно сопоставлять «сок добрий» с «Сок Добрый Яблочный», а также «0,650 кг» = «650г», «0,5л» = «500мл»
String normalizeProductNameForMatch(String text) {
  final decoded = CyrillicDecoder.decode(text);
  var out = decoded
      .toLowerCase()
      .replaceAll('ё', 'е')
      .replaceAll('ғ', 'г')
      .replaceAll('қ', 'к')
      .replaceAll('ҳ', 'х')
      .replaceAll('ӯ', 'у')
      .replaceAll('ҷ', 'ч')
      .replaceAll('ӣ', 'и');

  // Унификация десятичных дробей и единиц измерения ДО удаления знаков препинания
  out = out.replaceAll(',', '.');
  out = out.replaceAllMapped(
    RegExp(r'(\d+(?:\.\d+)?)\s*(кг|kg)(?![\p{L}])', unicode: true),
    (m) {
      final v = double.tryParse(m.group(1) ?? '');
      if (v == null || v <= 0) return m.group(0) ?? '';
      final g = (v * 1000).round();
      return ' ${g}г ';
    },
  );
  out = out.replaceAllMapped(
    RegExp(r'(\d+(?:\.\d+)?)\s*(литр(?:а|ов)?|л\.?|l)(?![\p{L}])', unicode: true),
    (m) {
      final v = double.tryParse(m.group(1) ?? '');
      if (v == null || v <= 0) return m.group(0) ?? '';
      final ml = (v * 1000).round();
      return ' ${ml}мл ';
    },
  );
  out = out.replaceAllMapped(
    RegExp(r'(\d+(?:\.\d+)?)\s*(гр\.?|г\.?|gr\.?|g)(?![\p{L}])', unicode: true),
    (m) {
      final v = double.tryParse(m.group(1) ?? '');
      if (v == null || v <= 0) return m.group(0) ?? '';
      final g = (v == v.roundToDouble()) ? v.round().toString() : v.toString();
      return ' ${g}г ';
    },
  );
  out = out.replaceAllMapped(
    RegExp(r'(\d+(?:\.\d+)?)\s*(мл\.?|ml)(?![\p{L}])', unicode: true),
    (m) {
      final v = double.tryParse(m.group(1) ?? '');
      if (v == null || v <= 0) return m.group(0) ?? '';
      final ml = (v == v.roundToDouble()) ? v.round().toString() : v.toString();
      return ' ${ml}мл ';
    },
  );

  return out
      .replaceAll(RegExp(r'[^\p{L}\p{N}\s]', unicode: true), ' ')
      .replaceAll(RegExp(r'ый(?=\s|$)'), 'ий')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}

class MatchCandidate {
  final Product product;
  final double score; // 0.0 to 1.0

  MatchCandidate({required this.product, required this.score});
}

class MatchingService {
  static final MatchingService _instance = MatchingService._internal();
  factory MatchingService() => _instance;
  MatchingService._internal();

  // Словарь синонимов: "s3::supplier::raw_name" -> productId (для 1-к-1 автопривязки)
  Map<String, int> _aliasDictionary = {};
  Map<String, int> get aliasDictionary => Map.unmodifiable(_aliasDictionary);

  // Мульти-вариантный словарь: если общее имя ("сок добрий") привязывалось к 2+ разным вкусам,
  // храним список всех productId, чтобы НЕ привязывать вслепую к одному вкусу, а показать их первыми!
  Map<String, List<int>> _multiAliases = {};

  // Обучаемая память исправлений пользователя: "rawOcrText" -> "cleanText"
  Map<String, String> _correctionsDictionary = {};

  // Память контрагентов: "rawSupplierOcr" -> { id: 1, name: "ООО Оби Зулол" }
  Map<String, Map<String, dynamic>> _supplierAliases = {};

  static const String _pendingAliasUpsertsKey = 'pending_alias_upsert_queue_v1';
  static const String _pendingAliasDeletesKey = 'pending_alias_delete_queue_v1';

  // Очистка всех связок товаров (пользовательский запрос "почисти все связанные товары")
  Future<void> clearAllAliases() async {
    _aliasDictionary.clear();
    _multiAliases.clear();
    _correctionsDictionary.clear();
    _supplierAliases.clear();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('supplier_aliases_dict');
    await prefs.remove('supplier_multi_aliases_dict');
    await prefs.remove('ocr_corrections_dict');
    await prefs.remove('counterparty_aliases_dict');
    await prefs.remove(_pendingAliasUpsertsKey);
    await prefs.remove(_pendingAliasDeletesKey);
    await prefs.setBool('aliases_cleaned_v1429', true);
  }

  int _resolveStoreId(int? storeId) {
    if (storeId != null && storeId > 0) return storeId;
    return ApiService().currentStoreId > 0 ? ApiService().currentStoreId : 3;
  }

  // Удаление конкретной связки (локально + сервер gusar.tj с офлайн-очередью)
  Future<AliasSyncResult> removeAlias(String supplierName, String rawName, {int? storeId, int? productId}) async {
    final sid = _resolveStoreId(storeId);
    final key = _buildKey(supplierName, rawName, storeId: sid);
    final globalKey = 's$sid::global::${_normalizeText(rawName)}';
    _aliasDictionary.remove(key);
    _multiAliases.remove(key);
    if (productId != null && productId > 0) {
      final list = List<int>.from(_multiAliases[globalKey] ?? const <int>[]);
      list.remove(productId);
      if (list.isEmpty) {
        _multiAliases.remove(globalKey);
        _aliasDictionary.remove(globalKey);
      } else {
        _multiAliases[globalKey] = list;
        if (list.length == 1) _aliasDictionary[globalKey] = list.first;
      }
    } else {
      _aliasDictionary.remove(globalKey);
      _multiAliases.remove(globalKey);
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('supplier_aliases_dict', jsonEncode(_aliasDictionary));
    await prefs.setString('supplier_multi_aliases_dict', jsonEncode(_multiAliases));

    final result = await ApiService().deleteSupplierAliasOnServer(
      supplierName: supplierName,
      rawName: rawName,
      productId: productId,
      storeId: sid,
    );
    if (result.isRetryLater) {
      await _enqueuePendingAliasDelete(
        storeId: sid,
        supplierName: supplierName,
        rawName: rawName,
        productId: productId,
      );
    }
    return result;
  }

  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    final alreadyCleaned = prefs.getBool('aliases_cleaned_v1429') ?? false;
    if (!alreadyCleaned) {
      await clearAllAliases();
      return;
    }

    final rawDict = prefs.getString('supplier_aliases_dict');
    if (rawDict != null) {
      try {
        final decoded = jsonDecode(rawDict) as Map<String, dynamic>;
        _aliasDictionary = decoded.map((k, v) => MapEntry(k, v as int));
        // Очищаем любые поврежденные / слишком короткие или общие ключи, а также фейковые ID
        _aliasDictionary.removeWhere((k, v) {
          if (v <= 0 || v >= 100000000 || (v >= 101 && v <= 110)) return true;
          final cleanKey = k.replaceAll('global::', '').replaceAll(RegExp(r'^.*?::'), '').trim();
          if (cleanKey.length < 5) return true;
          const genericWords = {'сливки', 'со вкусом', 'сыр', 'соль', 'шоколад', 'конфеты', 'печенье', 'молоко', 'масло', 'сахар'};
          return genericWords.contains(cleanKey);
        });
      } catch (_) {}
    }

    final rawMulti = prefs.getString('supplier_multi_aliases_dict');
    if (rawMulti != null) {
      try {
        final decoded = jsonDecode(rawMulti) as Map<String, dynamic>;
        _multiAliases = decoded.map((k, v) => MapEntry(
              k,
              (v is List)
                  ? v.map((e) => int.tryParse(e.toString()) ?? 0).where((id) => id > 0 && id < 100000000).toList()
                  : <int>[],
            ));
      } catch (_) {}
    }

    final rawCorrections = prefs.getString('ocr_corrections_dict');
    if (rawCorrections != null) {
      try {
        final decoded = jsonDecode(rawCorrections) as Map<String, dynamic>;
        _correctionsDictionary = decoded.map((k, v) => MapEntry(k, v.toString()));
      } catch (_) {}
    }

    final rawSuppliers = prefs.getString('counterparty_aliases_dict');
    if (rawSuppliers != null) {
      try {
        final decoded = jsonDecode(rawSuppliers) as Map<String, dynamic>;
        _supplierAliases = decoded.map((k, v) => MapEntry(k, v as Map<String, dynamic>));
        // Очищаем любые поврежденные псевдо-ID (таймстампы >= 1,000,000)
        _supplierAliases.removeWhere((k, v) {
          final id = v['id'] is int ? v['id'] as int : int.tryParse(v['id']?.toString() ?? '0') ?? 0;
          return id <= 0 || id >= 1000000;
        });
      } catch (_) {}
    }
  }

  // Сохранение привязки контрагента из базы (изолировано по store_id)
  Future<void> saveSupplierAlias(String rawOcrSupplier, int supplierId, String supplierName, {int? storeId}) async {
    // Никогда не сохраняем клиентские псевдо-ID (таймстампы)
    if (supplierId <= 0 || supplierId >= 1000000) return;
    final sid = _resolveStoreId(storeId);
    final norm = _normalizeText(rawOcrSupplier);
    if (norm.isEmpty) return;
    _supplierAliases['s$sid::$norm'] = {'id': supplierId, 'name': supplierName, 'store_id': sid};
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('counterparty_aliases_dict', jsonEncode(_supplierAliases));
  }

  Map<String, dynamic>? matchSupplier(String rawSupplier, {int? storeId}) {
    final sid = _resolveStoreId(storeId);
    final prefix = 's$sid::';
    final norm = _normalizeText(rawSupplier);
    if (norm.isEmpty) return null;
    Map<String, dynamic>? res;
    if (_supplierAliases.containsKey('$prefix$norm')) {
      res = _supplierAliases['$prefix$norm'];
    } else {
      for (var entry in _supplierAliases.entries) {
        if (!entry.key.startsWith(prefix)) continue;
        final cleanEntryKey = entry.key.substring(prefix.length);
        if (cleanEntryKey.length > 3 && (norm.contains(cleanEntryKey) || cleanEntryKey.contains(norm))) {
          res = entry.value;
          break;
        }
      }
    }
    if (res != null) {
      final id = res['id'] is int ? res['id'] as int : int.tryParse(res['id']?.toString() ?? '0') ?? 0;
      if (id <= 0 || id >= 1000000) return null;
    }
    return res;
  }

  String _buildKey(String supplier, String rawName, {int? storeId}) {
    final sid = _resolveStoreId(storeId);
    final supNorm = _normalizeText(supplier);
    final effectiveSup = supNorm.isNotEmpty ? supNorm : 'default';
    return 's$sid::$effectiveSup::${_normalizeText(rawName)}';
  }

  String _buildSupplierIdKey(int supplierId, String rawName, {int? storeId}) {
    final sid = _resolveStoreId(storeId);
    return 's$sid::supid::$supplierId::${_normalizeText(rawName)}';
  }

  // 1. Привязать навсегда по сканированию штрихкода (Scan to Bind)
  Future<bool> bindItemByBarcode({
    required InvoiceItem item,
    required String barcode,
    required String supplierName,
    required List<Product> catalog,
    int? storeId,
  }) async {
    Product? matchedProduct;
    try {
      matchedProduct = catalog.firstWhere((p) => p.barcode == barcode.trim());
    } catch (_) {
      matchedProduct = null;
    }

    if (matchedProduct != null) {
      applyMatch(item, matchedProduct, confidence: 1.0);
      await saveAlias(supplierName, item.rawName, matchedProduct.id, storeId: storeId ?? matchedProduct.storeId);
      return true;
    }
    return false;
  }

  Future<void> _enqueuePendingAliasUpsert({
    required int storeId,
    required String supplierName,
    required String rawName,
    required int productId,
    int? supplierId,
    double? buyPrice,
    bool replaceForRawName = false,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_pendingAliasUpsertsKey);
    final List<dynamic> list = (raw != null && raw.isNotEmpty) ? List<dynamic>.from(jsonDecode(raw) as List) : <dynamic>[];
    final key = '$storeId::${_normalizeText(supplierName)}::${_normalizeText(rawName)}';
    list.removeWhere((e) => e is Map && e['dedup_key'] == key);
    list.add({
      'dedup_key': key,
      'store_id': storeId,
      'supplier_name': supplierName.trim(),
      'raw_name': rawName.trim(),
      'product_id': productId,
      if (supplierId != null && supplierId > 0) 'supplier_id': supplierId,
      if (buyPrice != null && buyPrice > 0) 'buy_price': buyPrice,
      'replace_for_raw_name': replaceForRawName,
    });
    await prefs.setString(_pendingAliasUpsertsKey, jsonEncode(list));
  }

  Future<void> _enqueuePendingAliasDelete({
    required int storeId,
    required String supplierName,
    required String rawName,
    int? productId,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_pendingAliasDeletesKey);
    final List<dynamic> list = (raw != null && raw.isNotEmpty) ? List<dynamic>.from(jsonDecode(raw) as List) : <dynamic>[];
    final key = '$storeId::${_normalizeText(supplierName)}::${_normalizeText(rawName)}::${productId ?? 0}';
    list.removeWhere((e) => e is Map && e['dedup_key'] == key);
    list.add({
      'dedup_key': key,
      'store_id': storeId,
      'supplier_name': supplierName.trim(),
      'raw_name': rawName.trim(),
      if (productId != null && productId > 0) 'product_id': productId,
    });
    await prefs.setString(_pendingAliasDeletesKey, jsonEncode(list));
  }

  Future<void> flushPendingAliasOps() async {
    final prefs = await SharedPreferences.getInstance();

    final rawDeletes = prefs.getString(_pendingAliasDeletesKey);
    if (rawDeletes != null && rawDeletes.isNotEmpty) {
      final List<dynamic> pending = List<dynamic>.from(jsonDecode(rawDeletes) as List);
      final List<dynamic> remaining = [];
      for (final item in pending) {
        if (item is! Map) continue;
        final res = await ApiService().deleteSupplierAliasOnServer(
          supplierName: (item['supplier_name'] ?? '').toString(),
          rawName: (item['raw_name'] ?? '').toString(),
          productId: int.tryParse(item['product_id']?.toString() ?? ''),
          storeId: int.tryParse(item['store_id']?.toString() ?? ''),
        );
        if (res.isRetryLater) remaining.add(item);
      }
      await prefs.setString(_pendingAliasDeletesKey, jsonEncode(remaining));
    }

    final rawUpserts = prefs.getString(_pendingAliasUpsertsKey);
    if (rawUpserts != null && rawUpserts.isNotEmpty) {
      final List<dynamic> pending = List<dynamic>.from(jsonDecode(rawUpserts) as List);
      final List<dynamic> remaining = [];
      for (final item in pending) {
        if (item is! Map) continue;
        final pid = int.tryParse(item['product_id']?.toString() ?? '') ?? 0;
        if (pid <= 0) continue;
        final res = await ApiService().saveSupplierAliasOnServer(
          supplierName: (item['supplier_name'] ?? '').toString(),
          rawName: (item['raw_name'] ?? '').toString(),
          productId: pid,
          supplierId: int.tryParse(item['supplier_id']?.toString() ?? ''),
          storeId: int.tryParse(item['store_id']?.toString() ?? ''),
          buyPrice: double.tryParse(item['buy_price']?.toString() ?? ''),
          replaceForRawName: item['replace_for_raw_name'] == true,
        );
        if (res.isRetryLater) remaining.add(item);
      }
      await prefs.setString(_pendingAliasUpsertsKey, jsonEncode(remaining));
    }
  }

  // Полная двусторонняя синхронизация с сервером gusar.tj для текущего магазина:
  // 1) отправляем накопленные локальные изменения (товары, алиасы, удаления)
  // 2) полностью обновляем ключи текущего store_id с сервера (удаления на сервере удаляются и на телефоне!)
  Future<void> syncFromServer({int? storeId}) async {
    final sid = _resolveStoreId(storeId);
    final storePrefix = 's$sid::';

    // 1. Сначала отправляем все накопленные офлайн-изменения
    await flushPendingAliasOps();
    await ApiService().flushPendingProductUpdates();

    // 2. Получаем актуальный снимок словаря с сервера
    final serverRows = await ApiService().fetchSupplierAliases(storeId: sid);
    if (serverRows.isEmpty) return;

    final Map<String, Set<int>> grouped = {};
    for (final row in serverRows) {
      final pid = row['product_id'] is int
          ? row['product_id'] as int
          : int.tryParse(row['product_id']?.toString() ?? '') ?? 0;
      if (pid <= 0 || pid >= 100000000 || (pid >= 101 && pid <= 110)) continue;
      final supId = int.tryParse(row['supplier_id']?.toString() ?? '') ?? 0;
      final supNorm = normalizeProductNameForMatch((row['supplier_name_norm'] ?? '').toString());
      final rawNorm = normalizeProductNameForMatch((row['raw_name_norm'] ?? row['raw_name'] ?? '').toString());
      if (rawNorm.length < 3) continue;

      if (supId > 0) {
        final supIdKey = 's$sid::supid::$supId::$rawNorm';
        grouped.putIfAbsent(supIdKey, () => <int>{}).add(pid);
      }
      final supKey = 's$sid::${supNorm.isNotEmpty ? supNorm : 'default'}::$rawNorm';
      final globalKey = 's$sid::global::$rawNorm';
      grouped.putIfAbsent(supKey, () => <int>{}).add(pid);
      grouped.putIfAbsent(globalKey, () => <int>{}).add(pid);
    }

    // Полная замена ключей текущего магазина (то, что удалено на сервере — удаляется и локально)
    _aliasDictionary.removeWhere((k, _) => k.startsWith(storePrefix));
    _multiAliases.removeWhere((k, _) => k.startsWith(storePrefix));

    for (final entry in grouped.entries) {
      final ids = entry.value.toList();
      _multiAliases[entry.key] = ids;
      if (ids.length == 1) {
        _aliasDictionary[entry.key] = ids.first;
      }
    }

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('supplier_aliases_dict', jsonEncode(_aliasDictionary));
    await prefs.setString('supplier_multi_aliases_dict', jsonEncode(_multiAliases));
  }

  // 2. Сохранение связки в постоянный обучаемый словарь магазина (локально + сервер gusar.tj)
  Future<AliasSyncResult> saveAlias(
    String supplierName,
    String rawName,
    int productId, {
    int? storeId,
    int? supplierId,
    double? buyPrice,
    bool replaceForRawName = false,
  }) async {
    if (productId <= 0 || productId >= 100000000 || (productId >= 101 && productId <= 110)) {
      return const AliasSyncResult(AliasSyncStatus.rejected, error: 'Некорректный ID товара');
    }
    final sid = _resolveStoreId(storeId);
    final key = _buildKey(supplierName, rawName, storeId: sid);
    final globalKey = 's$sid::global::${_normalizeText(rawName)}';
    final List<String> keysToUpdate = [key, globalKey];
    if (supplierId != null && supplierId > 0 && supplierId < 1000000) {
      keysToUpdate.insert(0, _buildSupplierIdKey(supplierId, rawName, storeId: sid));
    }

    // Сначала отправляем на сервер, чтобы проверки (категория/вес/цена) сработали честно!
    final syncResult = await ApiService().saveSupplierAliasOnServer(
      supplierName: supplierName,
      rawName: rawName,
      productId: productId,
      supplierId: supplierId,
      storeId: sid,
      buyPrice: buyPrice,
      replaceForRawName: replaceForRawName,
    );

    if (syncResult.isRejected) {
      return syncResult;
    }

    for (final k in keysToUpdate) {
      if (replaceForRawName && k != globalKey) {
        _multiAliases[k] = <int>[productId];
        _aliasDictionary[k] = productId;
        continue;
      }
      final existingList = List<int>.from(_multiAliases[k] ?? <int>[]);
      if (!existingList.contains(productId)) {
        existingList.insert(0, productId);
      }
      _multiAliases[k] = existingList;
      if (existingList.length == 1) {
        _aliasDictionary[k] = productId;
      } else {
        // Обнаружен второй вариант на то же общее название — храним все варианты для 1-тап выбора!
        _aliasDictionary.remove(k);
      }
    }

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('supplier_aliases_dict', jsonEncode(_aliasDictionary));
    await prefs.setString('supplier_multi_aliases_dict', jsonEncode(_multiAliases));

    if (syncResult.isRetryLater) {
      await _enqueuePendingAliasUpsert(
        storeId: sid,
        supplierName: supplierName,
        rawName: rawName,
        productId: productId,
        supplierId: supplierId,
        buyPrice: buyPrice,
        replaceForRawName: replaceForRawName,
      );
    }

    return syncResult;
  }

  // 3. Запоминание ручного исправления названия (самообучение системы)
  Future<void> learnCorrection({required String rawOcrText, required String cleanText}) async {
    final normRaw = _normalizeText(rawOcrText);
    final normClean = cleanText.trim();
    if (normRaw.isNotEmpty && normClean.isNotEmpty && normRaw != _normalizeText(normClean)) {
      _correctionsDictionary[normRaw] = normClean;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('ocr_corrections_dict', jsonEncode(_correctionsDictionary));
    }
  }

  String applyCorrection(String rawText) {
    final norm = _normalizeText(rawText);
    if (norm.isEmpty) return rawText;

    // 1. Точное совпадение
    if (_correctionsDictionary.containsKey(norm)) {
      return _correctionsDictionary[norm]!;
    }

    // 2. Нечеткое совпадение по схожести токенов (защита от мелких дефектов сканирования)
    final inputTokens = norm.split(' ').where((t) => t.length > 2).toSet();
    if (inputTokens.isNotEmpty) {
      for (var entry in _correctionsDictionary.entries) {
        final keyTokens = entry.key.split(' ').where((t) => t.length > 2).toSet();
        if (keyTokens.isNotEmpty) {
          final intersect = inputTokens.intersection(keyTokens).length;
          final union = inputTokens.union(keyTokens).length;
          if (union > 0 && (intersect / union) >= 0.75) {
            return entry.value;
          }
        }
      }
    }

    return rawText;
  }

  int get rememberedAliasesCount => _aliasDictionary.length;
  int get rememberedCorrectionsCount => _correctionsDictionary.length;
  int get rememberedSuppliersCount => _supplierAliases.length;

  // 4. Автоматическое сопоставление накладной с каталогом товаров gusar.tj с приоритетом памяти (строго по store_id)
  void autoMatchDocument(InvoiceDocument doc, List<Product> catalog) {
    final sid = _resolveStoreId(doc.storeId);
    final storePrefix = 's$sid::';
    // Фильтруем каталог строго по магазину документа
    final storeCatalog = catalog.where((p) => p.storeId <= 0 || p.storeId == sid).toList();

    // Шаг -1: Проверяем память контрагентов текущего магазина
    if (doc.supplierId == null) {
      final matchedSup = matchSupplier(doc.supplierName, storeId: sid);
      if (matchedSup != null) {
        doc.supplierId = matchedSup['id'] as int;
        doc.supplierName = matchedSup['name'] as String;
      }
    }

    // Шаг -0.5: Применяем запомненный шаблон поставщика (повторные закупки матчатся мгновенно)
    final template = InvoiceTemplateService().findTemplateForSupplier(doc.supplierName);
    if (template != null) {
      InvoiceTemplateService().applyTemplateToDocument(doc, template);
    }

    for (var item in doc.items) {
      // Шаг 0: Применяем ранее выученные исправления названия
      final correctedName = applyCorrection(item.rawName);
      if (correctedName != item.rawName) {
        item.rawName = correctedName;
      }

      if (item.matchedProductId != null) continue;

      // Шаг 1: Приоритет: supplier_id -> нормализованное имя поставщика -> глобальный ключ
      final supIdKey = (doc.supplierId != null && doc.supplierId! > 0)
          ? _buildSupplierIdKey(doc.supplierId!, item.rawName, storeId: sid)
          : null;
      final key = _buildKey(doc.supplierName, item.rawName, storeId: sid);
      final globalKey = 's$sid::global::${_normalizeText(item.rawName)}';

      // Специфическая привязка поставщика ВСЕГДА важнее многовариантного globalKey!
      int? savedId = (supIdKey != null ? _aliasDictionary[supIdKey] : null) ?? _aliasDictionary[key];

      final globalMultiIds = _multiAliases[globalKey];
      final bool isGlobalAmbiguous = globalMultiIds != null && globalMultiIds.length > 1;
      if (savedId == null && !isGlobalAmbiguous) {
        savedId = _aliasDictionary[globalKey];
      }

      // Нечёткий поиск по уже выученным синонимам (работает даже при 2+ токенах с единицами вроде "йогурт 330мл")
      if (savedId == null) {
        final normItem = _normalizeText(item.rawName);
        final itemTokens = normItem.split(' ').where((t) => t.length >= 2).toSet();
        if (itemTokens.length >= 2) {
          double bestScore = 0.0;
          for (var entry in _aliasDictionary.entries) {
            if (!entry.key.startsWith(storePrefix)) continue;
            final keyStr = entry.key.split('::').last;
            final keyTokens = keyStr.split(' ').where((t) => t.length >= 2).toSet();
            if (keyTokens.length >= 2) {
              final inter = itemTokens.intersection(keyTokens).length;
              final union = itemTokens.union(keyTokens).length;
              final sim = union > 0 ? (inter / union) : 0.0;
              if (sim >= 0.85 && sim > bestScore) {
                bestScore = sim;
                savedId = entry.value;
              }
            }
          }
        }
      }

      if (savedId != null) {
        try {
          final prod = storeCatalog.firstWhere((p) => p.id == savedId);
          applyMatch(item, prod, confidence: 1.0);
          continue;
        } catch (_) {}
      }

      // Шаг 2: Если у строки есть распознанный штрихкод
      if (item.barcode != null && item.barcode!.isNotEmpty) {
        try {
          final prod = storeCatalog.firstWhere((p) => p.barcode == item.barcode);
          applyMatch(item, prod, confidence: 0.99);
          continue;
        } catch (_) {}
      }

      // Шаг 3: Нечеткое семантическое сопоставление (Fuzzy Match)
      // В приёмке товаров строго требуется точность >= 85%, чтобы конфеты не матчились на шоколад
      final candidates = getCandidates(item.rawName, storeCatalog, limit: 1, storeId: sid, supplierName: doc.supplierName);
      if (candidates.isNotEmpty && candidates.first.score >= 0.85 && !isGlobalAmbiguous) {
        applyMatch(item, candidates.first.product, confidence: candidates.first.score);
      }
    }
  }

  void applyMatch(InvoiceItem item, Product product, {required double confidence}) {
    item.matchedProductId = product.id;
    item.matchedProductName = product.name;
    item.matchedBarcode = product.barcode;
    item.currentRetailPrice = product.price;
    item.lastBuyPrice = product.costPrice > 0 ? product.costPrice : null;
    item.matchConfidence = confidence;
    item.status = ItemStatus.matched;
  }

  // 5. Получение ТОП-3 похожих кандидатов для 1-тап выбора (с приоритетом известных вариантов из словаря)
  List<MatchCandidate> getCandidates(String rawName, List<Product> catalog, {int limit = 3, int? storeId, String? supplierName}) {
    final cleanInput = _normalizeText(rawName);
    final inputTokens = cleanInput.split(' ').where((t) => t.length > 1).toSet();

    final sid = _resolveStoreId(storeId);
    final Set<int> preferredIds = <int>{};
    if (supplierName != null && supplierName.trim().isNotEmpty) {
      preferredIds.addAll(_multiAliases[_buildKey(supplierName, rawName, storeId: sid)] ?? const <int>[]);
    }
    preferredIds.addAll(_multiAliases['s$sid::global::$cleanInput'] ?? const <int>[]);

    final List<MatchCandidate> scoredList = [];

    for (var prod in catalog) {
      if (preferredIds.contains(prod.id)) {
        scoredList.add(MatchCandidate(product: prod, score: 0.98));
        continue;
      }

      final cleanTarget = _normalizeText(prod.name);
      final targetTokens = cleanTarget.split(' ').where((t) => t.length > 1).toSet();

      if (inputTokens.isEmpty || targetTokens.isEmpty) continue;

      final intersection = inputTokens.intersection(targetTokens).length;
      final union = inputTokens.union(targetTokens).length;
      double score = union > 0 ? (intersection / union) : 0.0;

      // Бонус если все слова из короткого названия накладной (например "сок добрий") входят в название товара базы ("сок добрый яблочный")
      if (inputTokens.length >= 2 && intersection == inputTokens.length) {
        score = (score + 0.2).clamp(0.0, 0.84);
      }

      // Бонус за точное вхождение подстроки дается только если короткая строка составляет не менее 65% длины длинной
      if (cleanTarget.length >= 8 && cleanInput.length >= 8) {
        if (cleanTarget.contains(cleanInput) || cleanInput.contains(cleanTarget)) {
          final shorter = cleanTarget.length < cleanInput.length ? cleanTarget.length : cleanInput.length;
          final longer = cleanTarget.length > cleanInput.length ? cleanTarget.length : cleanInput.length;
          if (shorter / longer >= 0.65) {
            score = (score + 0.3).clamp(0.0, 1.0);
          }
        }
      }

      if (score > 0.25) {
        scoredList.add(MatchCandidate(product: prod, score: score));
      }
    }

    scoredList.sort((a, b) => b.score.compareTo(a.score));
    return scoredList.take(limit).toList();
  }

  String _normalizeText(String text) => normalizeProductNameForMatch(text);
}
