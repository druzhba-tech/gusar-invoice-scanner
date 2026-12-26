import 'dart:convert';
import 'dart:io';
import 'package:dio/dio.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/product.dart';
import '../models/supplier.dart';
import '../models/invoice_document.dart';
import '../models/invoice_item.dart';
import '../utils/image_utils.dart';
import 'local_storage_service.dart';

/// Извлекает только чистый последовательный номер накладной (1..99999),
/// игнорируя авто-заглушки вида "№ 1502", даты или штрихкоды.
int? extractStrictSequentialInvoiceNumber(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  if (!RegExp(r'^\d{1,5}$').hasMatch(trimmed)) return null;
  final parsed = int.tryParse(trimmed);
  if (parsed == null || parsed <= 0 || parsed >= 100000) return null;
  return parsed;
}

/// Формирует безопасный список привязанных товаров для черновика 'pending' на сервере:
/// включает только позиции с реальным ID товара из базы (исключает непривязанные и тестовые ID).
List<Map<String, dynamic>> buildPendingPurchaseItemsPayload(List<InvoiceItem> items) {
  final List<Map<String, dynamic>> payload = [];
  for (final item in items) {
    final productId = item.matchedProductId;
    if (productId == null ||
        productId <= 0 ||
        productId >= 100000000 ||
        (productId >= 101 && productId <= 110)) {
      continue;
    }
    final rawQty = item.verifiedQuantity > 0 ? item.verifiedQuantity : item.quantity;
    final double cleanQty = double.tryParse(rawQty.toStringAsFixed(3)) ?? rawQty;
    final double cleanBuy = item.buyPrice >= 0
        ? (double.tryParse(item.buyPrice.toStringAsFixed(2)) ?? item.buyPrice)
        : 0.0;
    final double? cleanRetail = item.currentRetailPrice != null && item.currentRetailPrice! > 0
        ? double.tryParse(item.currentRetailPrice!.toStringAsFixed(2))
        : null;

    final double cleanDiscount = item.discount > 0
        ? (double.tryParse(item.discount.clamp(0.0, item.grossTotal).toStringAsFixed(2)) ?? 0.0)
        : 0.0;

    payload.add({
      'product_id': productId,
      'quantity': cleanQty > 0 ? cleanQty : 1.0,
      'buy_price': cleanBuy >= 0 ? cleanBuy : 0.0,
      'discount': cleanDiscount,
      if (cleanRetail != null) 'retail_price': cleanRetail,
      if (cleanRetail != null) 'sell_price': cleanRetail,
    });
  }
  return payload;
}

/// Результат синхронизации синонима (алиаса) с сервером gusar.tj
enum AliasSyncStatus { synced, retryLater, rejected }

class AliasSyncResult {
  final AliasSyncStatus status;
  final String? error;
  const AliasSyncResult(this.status, {this.error});

  bool get isSynced => status == AliasSyncStatus.synced;
  bool get isRejected => status == AliasSyncStatus.rejected;
  bool get isRetryLater => status == AliasSyncStatus.retryLater;
}

class ApiService {
  static final ApiService _instance = ApiService._internal();
  factory ApiService() => _instance;
  ApiService._internal();

  late Dio _dio;
  String baseUrl = 'https://gusar.tj';
  String? authToken;
  String currentUsername = '';
  int currentStoreId = 3; // По умолчанию магазин Мағозаи Дарё (#3)
  String currentStoreName = 'Мағозаи Дарё';
  List<Map<String, dynamic>> accessibleStores = [];

  String? lastSubmitError;
  String? lastCreateProductError;
  String? lastUpdateProductError;
  bool lastUpdateProductWasNetworkError = false;
  String? lastSaveAliasError;
  bool _isRefreshingToken = false;
  static const String _pendingProductQueueKey = 'pending_product_updates_queue_v1';

  String? _extractRoleFromJwt(String token) {
    try {
      final parts = token.split('.');
      if (parts.length == 3) {
        final normalized = base64Url.normalize(parts[1]);
        final payloadStr = utf8.decode(base64Url.decode(normalized));
        final payload = jsonDecode(payloadStr);
        if (payload is Map && payload['role'] != null) {
          return payload['role'].toString().trim().toUpperCase();
        }
      }
    } catch (_) {}
    return null;
  }

  /// Если пользователь НЕ SUPERADMIN и в его JWT-токене закреплён store_id,
  /// возвращаем этот store_id — приложение НЕ имеет права слать запросы к другому магазину (иначе 403!).
  int? get jwtLockedStoreId {
    final tok = authToken;
    if (tok == null || tok.isEmpty) return null;
    final role = _extractRoleFromJwt(tok);
    if (role == 'SUPERADMIN' || role == 'SUPER_ADMIN') return null;
    final jwtSid = _extractStoreIdFromJwt(tok);
    return (jwtSid != null && jwtSid > 0) ? jwtSid : null;
  }

  bool get isSuperAdmin {
    final tok = authToken;
    if (tok == null || tok.isEmpty) return false;
    final role = _extractRoleFromJwt(tok);
    return role == 'SUPERADMIN' || role == 'SUPER_ADMIN';
  }

  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    baseUrl = prefs.getString('api_base_url') ?? 'https://gusar.tj';
    authToken = prefs.getString('auth_token');
    currentUsername = (prefs.getString('logged_username') ?? prefs.getString('saved_username') ?? '').trim();
    final savedId = prefs.getInt('store_id');
    final savedName = prefs.getString('store_name');
    final lockedId = jwtLockedStoreId;
    if (lockedId != null && lockedId > 0) {
      currentStoreId = lockedId;
      await prefs.setInt('store_id', lockedId);
      if (savedId == lockedId && savedName != null && savedName.trim().isNotEmpty) {
        currentStoreName = savedName.trim();
      } else {
        currentStoreName = lockedId == 3
            ? 'Мағозаи Дарё'
            : (lockedId == 2 ? 'Мағозаи Арзон' : 'Магазин gusar.tj #$lockedId');
        await prefs.setString('store_name', currentStoreName);
      }
    } else if (savedId != null && savedId > 0 && savedName != null && savedName.trim().isNotEmpty && !savedName.contains('Тестӣ') && !savedName.contains('намунавӣ')) {
      currentStoreId = savedId;
      currentStoreName = (savedId == 3) ? 'Мағозаи Дарё' : savedName.trim();
    } else {
      currentStoreId = (savedId != null && savedId > 0) ? savedId : 3;
      currentStoreName = (currentStoreId == 3) ? 'Мағозаи Дарё' : 'Мағозаи Дарё';
    }

    final savedAcc = prefs.getString('accessible_stores_list');
    if (savedAcc != null) {
      try {
        final decoded = jsonDecode(savedAcc) as List;
        accessibleStores = decoded
            .map((e) => Map<String, dynamic>.from(e as Map))
            .where((s) => (s['id'] ?? 0) > 0 && (s['name'] ?? '').toString().trim().isNotEmpty)
            .toList();
      } catch (_) {}
    }
    if (accessibleStores.isEmpty) {
      accessibleStores = [
        {'id': currentStoreId, 'name': currentStoreName, 'address': 'Магазин gusar.tj'}
      ];
    }

    _dio = Dio(
      BaseOptions(
        baseUrl: baseUrl,
        connectTimeout: const Duration(seconds: 60),
        receiveTimeout: const Duration(seconds: 60),
        sendTimeout: const Duration(seconds: 60),
        headers: {
          'Content-Type': 'application/json',
          'Accept': 'application/json',
          'X-Store-ID': currentStoreId.toString(),
          if (authToken != null) 'Authorization': 'Bearer $authToken',
        },
      ),
    );

    // Перехватчик для автоматического обновления токена при 401 (Session Expired Shield)
    _dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (authToken != null && authToken!.isNotEmpty) {
            options.headers['Authorization'] = 'Bearer $authToken';
          }
          // Защита от 403 Cross-Store: для не-SUPERADMIN всегда принудительно синхронизируем store_id из JWT
          final lockedSid = jwtLockedStoreId;
          if (lockedSid != null && lockedSid > 0) {
            currentStoreId = lockedSid;
            if (options.queryParameters.containsKey('store_id')) {
              options.queryParameters['store_id'] = lockedSid;
            }
            if (options.data is Map) {
              final map = Map<String, dynamic>.from(options.data as Map);
              if (map.containsKey('store_id')) map['store_id'] = lockedSid;
              if (map.containsKey('storeId')) map['storeId'] = lockedSid;
              options.data = map;
            }
          }
          options.headers['X-Store-ID'] = currentStoreId.toString();
          return handler.next(options);
        },
        onError: (DioException error, handler) async {
          // Если токен протух (401), пробуем тихий вход с сохранёнными логином и паролем
          if (error.response?.statusCode == 401 && !error.requestOptions.path.contains('/login')) {
            final refreshed = await _trySilentReLogin();
            if (refreshed) {
              final opts = error.requestOptions;
              opts.headers['Authorization'] = 'Bearer $authToken';
              opts.headers['X-Store-ID'] = currentStoreId.toString();
              try {
                final retryResponse = await _dio.fetch(opts);
                return handler.resolve(retryResponse);
              } catch (retryErr) {
                return handler.next(error);
              }
            }
          }
          return handler.next(error);
        },
      ),
    );
  }

  // Тихий перезапуск сессии при истечении срока JWT-токена
  Future<bool> _trySilentReLogin() async {
    if (_isRefreshingToken) return false;
    _isRefreshingToken = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      String? savedUser = prefs.getString('saved_username') ?? prefs.getString('logged_username');
      String? savedPass = prefs.getString('saved_password');

      if (savedUser == null || savedPass == null || savedUser.isEmpty || savedPass.isEmpty) {
        final accs = await getSavedAccounts(filterStoreId: currentStoreId);
        for (final a in accs) {
          final u = (a['username'] ?? '').toString().trim();
          final p = (a['password'] ?? '').toString();
          if (u.isNotEmpty && p.isNotEmpty) {
            savedUser = u;
            savedPass = p;
            break;
          }
        }
      }

      if (savedUser == null || savedPass == null || savedUser.isEmpty || savedPass.isEmpty) {
        _isRefreshingToken = false;
        return false;
      }

      final isolatedDio = Dio(BaseOptions(
        baseUrl: baseUrl,
        connectTimeout: const Duration(seconds: 10),
        receiveTimeout: const Duration(seconds: 10),
      ));

      Response? response;
      try {
        response = await isolatedDio.post('/api/admin/login', data: {
          'username': savedUser,
          'password': savedPass,
        });
      } catch (_) {
        response = await isolatedDio.post('/api/auth/login', data: {
          'username': savedUser,
          'password': savedPass,
        });
      }

      if (response != null && (response.statusCode == 200 || response.statusCode == 201) && response.data != null) {
        final token = response.data['token']?.toString() ??
            response.data['accessToken']?.toString() ??
            response.data['data']?['token']?.toString();
        if (token != null && token.isNotEmpty) {
          updateToken(token);
          _isRefreshingToken = false;
          return true;
        }
      }
    } catch (e) {
      print('Silent re-login failed: $e');
    }
    _isRefreshingToken = false;
    return false;
  }

  void updateToken(String token) async {
    authToken = token;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('auth_token', token);
    _dio.options.headers['Authorization'] = 'Bearer $token';
    _dio.options.headers['X-Store-ID'] = currentStoreId.toString();
  }

  void updateBaseUrl(String url) async {
    baseUrl = url;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('api_base_url', url);
    _dio.options.baseUrl = url;
  }

  Future<void> updateStore(int id, String name) async {
    final lockedSid = jwtLockedStoreId;
    final validId = (lockedSid != null && lockedSid > 0) ? lockedSid : (id > 0 ? id : 3);
    final validName = (lockedSid != null && lockedSid > 0 && id != lockedSid)
        ? (lockedSid == 3 ? 'Мағозаи Дарё' : (lockedSid == 2 ? 'Мағозаи Арзон' : 'Магазин gusar.tj #$lockedSid'))
        : (name.trim().isNotEmpty ? name.trim() : 'Мағозаи Дарё');
    currentStoreId = validId;
    currentStoreName = validName;
    _cachedProducts = []; // ВАЖНО: очищаем память от товаров старого магазина!
    _cachedSuppliers = []; // ВАЖНО: очищаем память от контрагентов старого магазина!
    _dio.options.headers['X-Store-ID'] = validId.toString();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('store_id', validId);
    await prefs.setString('store_name', validName);
    await prefs.remove('cached_products_list'); // Очищаем кэш старого магазина
    await prefs.remove('cached_suppliers_list'); // Очищаем кэш контрагентов старого магазина
  }

  void updateStoreId(int id) async {
    final lockedSid = jwtLockedStoreId;
    final validId = (lockedSid != null && lockedSid > 0) ? lockedSid : (id > 0 ? id : 3);
    currentStoreId = validId;
    _cachedProducts = [];
    _cachedSuppliers = [];
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('store_id', validId);
    await prefs.remove('cached_products_list');
    await prefs.remove('cached_suppliers_list');
  }

  // Загрузка подразделений/складов напрямую из базы gusar.tj (публичный + супер-админский эндпоинты)
  Future<List<Map<String, dynamic>>> fetchStores() async {
    final Map<int, Map<String, dynamic>> storeMap = {
      1: {'id': 1, 'name': 'Ашам Маркет', 'address': 'База gusar.tj', 'is_active': true},
      2: {'id': 2, 'name': 'Мағозаи Арзон', 'address': 'деҳаи Ғӯсар, шаҳри Панҷакент', 'subdomain': 'arzon', 'is_active': true},
      3: {'id': 3, 'name': 'Мағозаи Дарё', 'address': 'деҳаи Ғӯсар, Мағозаи Дарё', 'subdomain': 'daryo', 'is_active': true},
      4: {'id': 4, 'name': 'Мағозаи Тестӣ', 'address': 'База gusar.tj', 'is_active': true},
      5: {'id': 5, 'name': 'Кафе «Амид»', 'address': 'деҳаи Навобод, шаҳри Панҷакент', 'subdomain': 'amid', 'is_active': true},
      6: {'id': 6, 'name': 'Мағозаи Б', 'address': 'База gusar.tj', 'is_active': true},
      7: {'id': 7, 'name': 'Алкомаркет №7 (Шароб ва Нӯшокиҳо)', 'address': 'База gusar.tj', 'is_active': true},
      8: {'id': 8, 'name': 'Кафеи Тестӣ', 'address': 'База gusar.tj', 'subdomain': 'testcafe8', 'is_active': false},
      9: {'id': 9, 'name': 'Аптекаи Шервон', 'address': 'База gusar.tj', 'is_active': true},
      10: {'id': 10, 'name': 'Кафе «Умар»', 'address': 'деҳаи Гусар, шаҳри Панҷакент', 'subdomain': 'umar', 'is_active': true},
    };

    try {
      Response? response;
      // 1. Сначала запрашиваем публичный каталог всех магазинов (всегда открыт, не требует прав суперадмина)
      try {
        response = await _dio.get('/api/public-stores').timeout(const Duration(seconds: 6));
      } catch (_) {
        // 2. Если публичный эндпоинт недоступен, пробуем админский эндпоинт
        response = await _dio.get('/api/stores').timeout(const Duration(seconds: 6));
      }

      if (response != null && response.statusCode == 200 && response.data != null) {
        final dynamic raw = response.data;
        List<dynamic> items = [];
        if (raw is List) {
          items = raw;
        } else if (raw is Map && raw['stores'] is List) {
          items = raw['stores'];
        } else if (raw is Map && raw['data'] is List) {
          items = raw['data'];
        }

        for (final e in items) {
          final id = e['id'] is int ? e['id'] as int : int.tryParse(e['id']?.toString() ?? '1') ?? 1;
          final name = e['name']?.toString() ?? 'Магазин gusar.tj #$id';
          final address = e['address']?.toString() ?? e['description']?.toString() ?? 'База gusar.tj';
          final subdomain = e['subdomain']?.toString() ?? '';
          final isActive = e['is_active'] == true || e['active'] == true || e['is_active'] == 1;
          storeMap[id] = {
            'id': id,
            'name': name,
            'address': address,
            'subdomain': subdomain,
            'is_active': isActive,
          };
        }
      }
    } catch (e) {
      print('fetchStores warning: $e');
    }

    // Всегда проверяем live-информацию о магазине #3 (Мағозаи Дарё)
    try {
      final s3Resp = await _dio.get('/api/store/3').timeout(const Duration(seconds: 4));
      if (s3Resp.statusCode == 200 && s3Resp.data != null && s3Resp.data['name'] != null) {
        storeMap[3] = {
          'id': 3,
          'name': s3Resp.data['name'].toString().trim(),
          'address': 'Мағозаи Дарё, gusar.tj',
          'subdomain': 'daryo',
          'is_active': s3Resp.data['is_active'] ?? true,
        };
      }
    } catch (_) {}

    final result = storeMap.values.toList();
    result.sort((a, b) => (a['id'] as int).compareTo(b['id'] as int));
    return result;
  }

  // Список сотрудников не хранится в публичном коде — используются только сохранённые на устройстве аккаунты
  static const List<Map<String, dynamic>> defaultStaffAccounts = [];

  // 0. Управление списком сохранённых аккаунтов (логинов и паролей) для быстрого входа
  Future<List<Map<String, dynamic>>> getSavedAccounts({int? filterStoreId}) async {
    final prefs = await SharedPreferences.getInstance();
    final List<Map<String, dynamic>> accounts = [];

    final rawJson = prefs.getString('saved_accounts_list');
    if (rawJson != null && rawJson.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawJson) as List;
        for (final item in decoded) {
          if (item is Map) {
            final u = (item['username'] ?? '').toString().trim();
            final p = (item['password'] ?? '').toString();
            if (u.isNotEmpty) {
              accounts.add(Map<String, dynamic>.from(item));
            }
          }
        }
      } catch (_) {}
    }

    // Автоматическая миграция последнего сохранённого логина и пароля, если его ещё нет в списке
    final legacyUser = (prefs.getString('saved_username') ?? prefs.getString('logged_username') ?? '').trim();
    final legacyPass = prefs.getString('saved_password') ?? '';
    if (legacyUser.isNotEmpty && legacyPass.isNotEmpty) {
      final exists = accounts.any((a) => (a['username'] ?? '').toString().trim().toLowerCase() == legacyUser.toLowerCase());
      if (!exists) {
        accounts.insert(0, {
          'username': legacyUser,
          'password': legacyPass,
          'store_id': prefs.getInt('store_id') ?? currentStoreId,
          'store_name': prefs.getString('store_name') ?? currentStoreName,
          'updated_at': DateTime.now().toIso8601String(),
        });
        await prefs.setString('saved_accounts_list', jsonEncode(accounts));
      }
    }

    // Подмешиваем известные аккаунты сети, если их ещё нет в списке
    for (final defAcc in defaultStaffAccounts) {
      final defUser = (defAcc['username'] as String).trim();
      final exists = accounts.any((a) => (a['username'] ?? '').toString().trim().toLowerCase() == defUser.toLowerCase());
      if (!exists) {
        String savedPassForDef = '';
        if (legacyUser.toLowerCase() == defUser.toLowerCase() && legacyPass.isNotEmpty) {
          savedPassForDef = legacyPass;
        }
        accounts.add({
          'username': defUser,
          'password': savedPassForDef,
          'store_id': defAcc['store_id'],
          'store_name': defAcc['store_name'],
          'role': defAcc['role'],
          'is_default': true,
        });
      }
    }

    if (filterStoreId != null && filterStoreId > 0) {
      // Сначала аккаунты для выбранного магазина, затем остальные
      final storeAccs = accounts.where((a) {
        final sid = a['store_id'] is int ? a['store_id'] as int : int.tryParse(a['store_id']?.toString() ?? '');
        return sid == filterStoreId;
      }).toList();
      final otherAccs = accounts.where((a) {
        final sid = a['store_id'] is int ? a['store_id'] as int : int.tryParse(a['store_id']?.toString() ?? '');
        return sid != filterStoreId;
      }).toList();
      return [...storeAccs, ...otherAccs];
    }

    return accounts;
  }

  Future<void> saveAccountCredentials(
    String username,
    String password, {
    int? storeId,
    String? storeName,
  }) async {
    final cleanUser = username.trim();
    if (cleanUser.isEmpty || password.isEmpty) return;

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('saved_username', cleanUser);
    await prefs.setString('saved_password', password);
    await prefs.setBool('remember_credentials', true);

    final accounts = await getSavedAccounts();
    Map<String, dynamic>? existing;
    for (final a in accounts) {
      if ((a['username'] ?? '').toString().trim().toLowerCase() == cleanUser.toLowerCase()) {
        existing = a;
        break;
      }
    }

    final resolvedStoreId = (storeId != null && storeId > 0)
        ? storeId
        : (existing?['store_id'] is int ? existing!['store_id'] as int : currentStoreId);
    final resolvedStoreName = (storeName != null && storeName.trim().isNotEmpty)
        ? storeName.trim()
        : ((existing?['store_name'] ?? '').toString().trim().isNotEmpty
            ? existing!['store_name'].toString().trim()
            : currentStoreName);

    accounts.removeWhere((a) => (a['username'] ?? '').toString().trim().toLowerCase() == cleanUser.toLowerCase());
    accounts.insert(0, {
      'username': cleanUser,
      'password': password,
      'store_id': resolvedStoreId,
      'store_name': resolvedStoreName,
      'updated_at': DateTime.now().toIso8601String(),
    });

    if (accounts.length > 20) {
      accounts.removeRange(20, accounts.length);
    }
    await prefs.setString('saved_accounts_list', jsonEncode(accounts));
  }

  Future<void> removeSavedAccount(String username) async {
    final cleanUser = username.trim().toLowerCase();
    final prefs = await SharedPreferences.getInstance();
    final accounts = await getSavedAccounts();
    accounts.removeWhere((a) => (a['username'] ?? '').toString().trim().toLowerCase() == cleanUser);
    await prefs.setString('saved_accounts_list', jsonEncode(accounts));

    final currentSaved = (prefs.getString('saved_username') ?? '').trim().toLowerCase();
    if (currentSaved == cleanUser) {
      if (accounts.isNotEmpty) {
        await prefs.setString('saved_username', (accounts.first['username'] ?? '').toString());
        await prefs.setString('saved_password', (accounts.first['password'] ?? '').toString());
      } else {
        await prefs.remove('saved_username');
        await prefs.remove('saved_password');
      }
    }
  }

  int? _extractStoreIdFromJwt(String token) {
    try {
      final parts = token.split('.');
      if (parts.length == 3) {
        final normalized = base64Url.normalize(parts[1]);
        final payloadStr = utf8.decode(base64Url.decode(normalized));
        final payload = jsonDecode(payloadStr);
        if (payload is Map) {
          final rawId = payload['store_id'] ?? payload['storeId'];
          if (rawId != null) {
            return int.tryParse(rawId.toString());
          }
        }
      }
    } catch (_) {}
    return null;
  }

  // 1. Авторизация сотрудника склада / товароведа с привязкой к выбранному или назначенному магазину
  Future<Map<String, dynamic>> login(
    String username,
    String password, {
    int? preferredStoreId,
    bool userExplicitlySelectedStore = false,
    bool remember = true,
  }) async {
    final prefs = await SharedPreferences.getInstance();

    // Всегда надежно сохраняем логин и пароль сотрудника в памяти приложения
    await saveAccountCredentials(username, password, storeId: preferredStoreId);

    try {
      Response? response;
      try {
        response = await _dio.post('/api/admin/login', data: {
          'username': username,
          'password': password,
        }).timeout(const Duration(seconds: 10));
      } catch (_) {
        // Запасной эндпоинт авторизации gusar.tj
        response = await _dio.post('/api/auth/login', data: {
          'username': username,
          'password': password,
        }).timeout(const Duration(seconds: 10));
      }

      if (response != null && (response.statusCode == 200 || response.statusCode == 201) && response.data != null) {
        final token = response.data['token']?.toString() ??
            response.data['accessToken']?.toString() ??
            response.data['data']?['token']?.toString() ??
            'session_${DateTime.now().millisecondsSinceEpoch}';
        updateToken(token);
        currentUsername = username.trim();
        await prefs.setString('logged_username', currentUsername);
        await prefs.setBool('is_authenticated', true);

        // 1. Сначала подгружаем актуальный список всех магазинов базы gusar.tj
        final allStores = await fetchStores();

        // 2. Определяем точный store_id пользователя с сервера и из токена:
        int? serverStoreId;
        String? userStoreName;
        String? userRole = response.data['role']?.toString().toUpperCase();

        if (response.data['store_id'] != null) {
          serverStoreId = int.tryParse(response.data['store_id'].toString());
        } else if (response.data['storeId'] != null) {
          serverStoreId = int.tryParse(response.data['storeId'].toString());
        }

        final dynamic rawUser = response.data['user'] ?? response.data['data']?['user'];
        if (rawUser is Map) {
          if (serverStoreId == null && rawUser['store_id'] != null) {
            serverStoreId = int.tryParse(rawUser['store_id'].toString());
          }
          if (rawUser['store_name'] != null && rawUser['store_name'].toString().trim().isNotEmpty) {
            userStoreName = rawUser['store_name'].toString().trim();
          } else if (rawUser['store'] is Map) {
            if (rawUser['store']['name'] != null) {
              userStoreName = rawUser['store']['name'].toString().trim();
            }
            if (serverStoreId == null && rawUser['store']['id'] != null) {
              serverStoreId = int.tryParse(rawUser['store']['id'].toString());
            }
          }
          if (rawUser['role'] != null) {
            userRole = rawUser['role'].toString().toUpperCase();
          }
        }

        // Проверяем store_id внутри JWT-токена
        serverStoreId ??= _extractStoreIdFromJwt(token);

        // 3. Запрашиваем точный профиль сотрудника из gusar.tj (/api/auth/me) если еще не определен сервером
        if (serverStoreId == null) {
          try {
            final meResp = await _dio.get(
              '/api/auth/me',
              options: Options(headers: {'Authorization': 'Bearer $token'}),
            ).timeout(const Duration(seconds: 6));

            if (meResp.statusCode == 200 && meResp.data != null) {
              final meData = meResp.data;
              if (meData['store_id'] != null) {
                serverStoreId = int.tryParse(meData['store_id'].toString());
              } else if (meData['storeId'] != null) {
                serverStoreId = int.tryParse(meData['storeId'].toString());
              }

              final dynamic meUser = meData['user'] ?? meData['data'];
              if (meUser is Map) {
                if (meUser['store_id'] != null) {
                  serverStoreId = int.tryParse(meUser['store_id'].toString()) ?? serverStoreId;
                } else if (meUser['storeId'] != null) {
                  serverStoreId = int.tryParse(meUser['storeId'].toString()) ?? serverStoreId;
                }

                if (meUser['store_name'] != null && meUser['store_name'].toString().trim().isNotEmpty) {
                  userStoreName = meUser['store_name'].toString().trim();
                } else if (meUser['store'] is Map) {
                  if (meUser['store']['id'] != null) {
                    serverStoreId = int.tryParse(meUser['store']['id'].toString()) ?? serverStoreId;
                  }
                  if (meUser['store']['name'] != null) {
                    userStoreName = meUser['store']['name'].toString().trim();
                  }
                }
              }
            }
          } catch (_) {}
        }

        // Если store_id определен сервером, сразу получаем живое название напрямую из базы gusar.tj
        if (serverStoreId != null && serverStoreId > 0) {
          try {
            final stResp = await _dio.get('/api/store/$serverStoreId').timeout(const Duration(seconds: 4));
            if (stResp.statusCode == 200 && stResp.data != null && stResp.data['name'] != null) {
              final liveName = stResp.data['name'].toString().trim();
              if (liveName.isNotEmpty) {
                userStoreName = liveName;
              }
            }
          } catch (_) {}
        }

        // Выбираем итоговый userStoreId:
        // 1. Для обычных сотрудников магазина (ADMIN/MANAGER/CASHIER/STOREKEEPER) магазин определяется
        //    строго по его логину и паролю на сервере (serverStoreId), чтобы номера и данные никогда не путались!
        //    Только SUPERADMIN может свободно переключать магазин на экране входа.
        final bool isSuperRole = userRole == 'SUPERADMIN' || userRole == 'SUPER_ADMIN';
        int? userStoreId;
        if (serverStoreId != null && serverStoreId > 0 && !isSuperRole) {
          userStoreId = serverStoreId;
        } else if (userExplicitlySelectedStore && preferredStoreId != null && preferredStoreId > 0) {
          userStoreId = preferredStoreId;
        } else if (serverStoreId != null && serverStoreId > 0) {
          userStoreId = serverStoreId;
        } else if (preferredStoreId != null && preferredStoreId > 0) {
          userStoreId = preferredStoreId;
        } else {
          // Ищем сохранённую привязку магазина именно для этого логина
          final savedAccs = await getSavedAccounts();
          for (final a in savedAccs) {
            if ((a['username'] ?? '').toString().trim().toLowerCase() == username.toLowerCase()) {
              final aId = a['store_id'] is int ? a['store_id'] as int : int.tryParse(a['store_id']?.toString() ?? '');
              if (aId != null && aId > 0) {
                userStoreId = aId;
                if ((a['store_name'] ?? '').toString().trim().isNotEmpty) {
                  userStoreName = a['store_name'].toString().trim();
                }
              }
              break;
            }
          }
        }

        // 4. Умное сопоставление логина сотрудника со списком магазинов gusar.tj
        if (userStoreId == null && allStores.isNotEmpty) {
          final cleanUser = username.toLowerCase().trim();
          final userDigits = cleanUser.replaceAll(RegExp(r'\D'), '');

          // Если в логине слово "дарё", "daryo" - это Мағозаи Дарё (#3)
          if (cleanUser.contains('дарё') || cleanUser.contains('daryo')) {
            userStoreId = 3;
            userStoreName = 'Мағозаи Дарё';
          }

          // Если в логине есть номер магазина (например "3" или "№3")
          if (userStoreId == null && userDigits.isNotEmpty) {
            final parsedDigit = int.tryParse(userDigits);
            if (parsedDigit != null && allStores.any((s) => s['id'] == parsedDigit)) {
              final matched = allStores.firstWhere((s) => s['id'] == parsedDigit);
              userStoreId = matched['id'] as int;
              userStoreName = matched['name'] as String;
            }
          }

          // Если в логине слово "тест", "намунав", "test" - это Мағозаи Дарё (#3)
          if (userStoreId == null && (cleanUser.contains('тест') || cleanUser.contains('намунав') || cleanUser.contains('test'))) {
            final matched = allStores.firstWhere((s) => s['id'] == 3, orElse: () => {});
            if (matched.isNotEmpty && matched['id'] != null) {
              userStoreId = 3;
              userStoreName = (matched['name'] ?? 'Мағозаи Дарё') as String;
            }
          }

          if (userStoreId == null) {
            final matched = allStores.firstWhere(
              (s) {
                final sub = (s['subdomain'] ?? '').toString().toLowerCase().trim();
                final sName = (s['name'] ?? '').toString().toLowerCase().trim();
                final bot = (s['bot_username'] ?? '').toString().toLowerCase().trim();
                final card = (s['bank_card'] ?? '').toString().toLowerCase().trim();
                final cardDigits = card.replaceAll(RegExp(r'\D'), '');

                if (sub.isNotEmpty && (sub == cleanUser || cleanUser.contains(sub) || sub.contains(cleanUser))) {
                  return true;
                }
                if (bot.isNotEmpty && (bot.contains(cleanUser) || cleanUser.contains(bot.replaceAll('_bot', '')))) {
                  return true;
                }
                if (userDigits.length >= 6 && cardDigits.contains(userDigits)) {
                  return true;
                }
                if (sName.isNotEmpty && (sName.contains(cleanUser) || cleanUser.contains(sName))) {
                  return true;
                }
                return false;
              },
              orElse: () => {},
            );

            if (matched.isNotEmpty && matched['id'] != null) {
              userStoreId = matched['id'] as int;
              userStoreName = matched['name'] as String;
            }
          }
        }

        // 5. Если всё еще не определен - используем выбранный на экране магазин или ранее сохраненный магазин!
        if (userStoreId == null && preferredStoreId != null && preferredStoreId > 0) {
          userStoreId = preferredStoreId;
        }
        if (userStoreId == null) {
          final previouslySavedId = prefs.getInt('store_id');
          if (previouslySavedId != null && previouslySavedId > 0 && allStores.any((s) => s['id'] == previouslySavedId)) {
            final matched = allStores.firstWhere((s) => s['id'] == previouslySavedId);
            userStoreId = matched['id'] as int;
            userStoreName = matched['name'] as String;
          }
        }

        // 6. Ищем точное название магазина в общем справочнике магазинов gusar.tj
        if (userStoreId != null && allStores.isNotEmpty) {
          final matched = allStores.firstWhere(
            (s) => (s['id'] as int) == userStoreId,
            orElse: () => {},
          );
          if (matched.isNotEmpty && matched['name'] != null) {
            userStoreName = matched['name'] as String;
          }
        }

        int assignedStoreId;
        String assignedStoreName;

        if (userStoreId != null && userStoreId > 0) {
          assignedStoreId = userStoreId;
          assignedStoreName = (userStoreName != null && userStoreName.trim().isNotEmpty)
              ? userStoreName.trim()
              : (allStores.firstWhere((s) => s['id'] == userStoreId, orElse: () => {})['name']?.toString() ?? 'Магазин gusar.tj #$userStoreId');
        } else {
          // Если магазин не определен ни сервером, ни пользователем - отдаем предпочтение Магазину #3 (Мағозаи Дарё)
          final defaultStore = allStores.firstWhere(
            (s) => s['id'] == 3,
            orElse: () => allStores.firstWhere(
              (s) => s['is_active'] == true && s['id'] != null && (s['id'] as int) >= 1,
              orElse: () => allStores.isNotEmpty
                  ? allStores.first
                  : {'id': 3, 'name': 'Мағозаи Дарё', 'address': 'Мағозаи Дарё, gusar.tj'},
            ),
          );
          assignedStoreId = defaultStore['id'] as int;
          assignedStoreName = (assignedStoreId == 3) ? 'Мағозаи Дарё' : (defaultStore['name'] as String);
        }

        // ВСЕГДА предоставляем сотруднику полный список доступных магазинов для свободного переключения
        accessibleStores = allStores.isNotEmpty ? allStores : [
          {'id': assignedStoreId, 'name': assignedStoreName, 'address': 'Магазин сотрудника $username'}
        ];

        // ВАЖНО: Обновляем текущий магазин и сохраняем привязку аккаунта к этому магазину!
        await updateStore(assignedStoreId, assignedStoreName);
        await saveAccountCredentials(username, password, storeId: assignedStoreId, storeName: assignedStoreName);
        await prefs.setString('accessible_stores_list', jsonEncode(accessibleStores));

        // Мгновенная синхронизация накладных этого магазина (чтобы видеть накладные магазина сразу при входе)
        try {
          await syncStoreInvoices(storeId: assignedStoreId, fastOnly: true);
        } catch (_) {}

        // Фоновая подгрузка каталога товаров и поставщиков без блокировки входа
        getSuppliers(forceRefresh: true).catchError((_) => <Supplier>[]);
        getProducts(forceRefresh: false).catchError((_) => <Product>[]);

        return {
          'success': true,
          'message': 'Добро пожаловать! Открыт магазин: $assignedStoreName',
          'store_name': assignedStoreName,
          'store_id': assignedStoreId,
        };
      }
      return {'success': false, 'message': 'Неверный логин или пароль.'};
    } on DioException catch (dioErr) {
      if (dioErr.response?.statusCode == 401 || dioErr.response?.statusCode == 403) {
        final errText = dioErr.response?.data?['message'] ?? dioErr.response?.data?['error'] ?? 'Неверный логин или пароль';
        return {'success': false, 'message': 'Ошибка авторизации ($errText).'};
      }
      // Строгий офлайн-вход: разрешается ТОЛЬКО если логин и пароль совпадают с ранее подтверждённым аккаунтом на устройстве!
      final savedAccounts = await getSavedAccounts();
      final matchedOffline = savedAccounts.firstWhere(
        (a) =>
            (a['username'] ?? '').toString().trim().toLowerCase() == username.trim().toLowerCase() &&
            (a['password'] ?? '').toString().isNotEmpty &&
            (a['password'] ?? '').toString() == password,
        orElse: () => {},
      );
      if (matchedOffline.isEmpty) {
        return {
          'success': false,
          'message': 'Нет связи с сервером gusar.tj. Для первого входа или смены пароля требуется интернет.',
        };
      }
      await prefs.setString('logged_username', username);
      await prefs.setBool('is_authenticated', true);
      final savedId = (matchedOffline['store_id'] is int ? matchedOffline['store_id'] as int : null) ??
          preferredStoreId ??
          prefs.getInt('store_id') ??
          currentStoreId;
      final fallbackId = savedId > 0 ? savedId : 3;
      final fallbackName = (matchedOffline['store_name'] ?? prefs.getString('store_name') ?? currentStoreName).toString();
      await updateStore(fallbackId, fallbackName);
      if (accessibleStores.isEmpty) {
        accessibleStores = [
          {'id': fallbackId, 'name': fallbackName, 'address': 'Магазин сотрудника $username'}
        ];
      }
      await prefs.setString('accessible_stores_list', jsonEncode(accessibleStores));
      return {
        'success': true,
        'message': 'Вход выполнен (офлайн-режим для $fallbackName).'
      };
    } catch (e) {
      return {
        'success': false,
        'message': 'Ошибка подключения к серверу gusar.tj. Проверьте интернет и повторите вход.',
      };
    }
  }

  Future<void> logout() async {
    authToken = null;
    currentUsername = '';
    _cachedProducts = [];
    _cachedSuppliers = [];
    final prefs = await SharedPreferences.getInstance();
    // ВАЖНО: сохраняем текущий магазин, чтобы при входе с другого аккаунта этого же магазина он не сбрасывался!
    final savedStoreId = prefs.getInt('store_id') ?? currentStoreId;
    final savedStoreName = prefs.getString('store_name') ?? currentStoreName;
    if (savedStoreId > 0) currentStoreId = savedStoreId;
    if (savedStoreName.trim().isNotEmpty) currentStoreName = savedStoreName.trim();

    await prefs.remove('auth_token');
    await prefs.setBool('is_authenticated', false);
    await prefs.remove('logged_username');
    // ВАЖНО: сохраняем saved_username, saved_password и saved_accounts_list, чтобы пароли НЕ слетали при выходе!
    await prefs.remove('cached_products_list');
    await prefs.remove('cached_suppliers_list');
    _dio.options.headers.remove('Authorization');
  }

  List<Product> _cachedProducts = [];
  List<Product> get cachedProducts => _cachedProducts;

  // Базовый стартовый каталог магазина для мгновенного отклика и офлайн-работы
  final List<Product> _seedProducts = [
    Product(id: 101, storeId: 1, name: 'Coca-Cola 0.5л', barcode: '5449000000996', price: 6.50, costPrice: 4.80, stockQuantity: 120),
    Product(id: 102, storeId: 1, name: 'Батончик Snickers Super 80г', barcode: '5000159461122', price: 9.00, costPrice: 6.90, stockQuantity: 85),
    Product(id: 103, storeId: 1, name: 'Масло растительное Олейна 1л', barcode: '4607065520015', price: 21.00, costPrice: 17.50, stockQuantity: 60),
    Product(id: 104, storeId: 1, name: 'Мука 1 сорт 50кг (Казахстан)', barcode: '4820000112233', price: 285.00, costPrice: 260.00, stockQuantity: 40),
    Product(id: 105, storeId: 1, name: 'Сахар песок белый 1кг', barcode: '4820000223344', price: 11.50, costPrice: 9.80, stockQuantity: 200),
    Product(id: 106, storeId: 1, name: 'Чай черный листовой 100г', barcode: '4780012345678', price: 14.00, costPrice: 10.50, stockQuantity: 75),
    Product(id: 107, storeId: 1, name: 'Молоко пастеризованное 1л', barcode: '4820000334455', price: 9.50, costPrice: 7.80, stockQuantity: 50),
    Product(id: 108, storeId: 1, name: 'Вода минеральная Сиёма 0.5л', barcode: '4820000445566', price: 3.50, costPrice: 2.20, stockQuantity: 300),
    Product(id: 109, storeId: 1, name: 'Печенье Юбилейное традиционное 112г', barcode: '4600648000012', price: 5.50, costPrice: 4.00, stockQuantity: 90),
    Product(id: 110, storeId: 1, name: 'Шоколад Алёнка молочный 100г', barcode: '4600605001234', price: 12.00, costPrice: 9.20, stockQuantity: 65),
  ];

  // 2. Получение актуального каталога товаров и остатков магазина из gusar.tj (кэш в SQLite по store_id)
  Future<List<Product>> getProducts({bool forceRefresh = false}) async {
    final targetStoreId = currentStoreId;

    if (!forceRefresh && _cachedProducts.isNotEmpty) {
      return _cachedProducts;
    }

    // Загрузка сохраненного кэша конкретного магазина из SQLite (быстро и без переполнения SharedPreferences)
    if (_cachedProducts.isEmpty && !forceRefresh) {
      try {
        final sqliteProds = await LocalStorageService().getProductsCache(targetStoreId);
        if (sqliteProds.isNotEmpty) {
          _cachedProducts = sqliteProds;
          return _cachedProducts;
        }
      } catch (_) {}
    }

    try {
      Response? response;
      // Запрос списка товаров конкретного магазина из gusar.tj
      try {
        response = await _dio.get(
          '/api/products',
          queryParameters: {
            'store_id': targetStoreId,
            'limit': 10000,
          },
        ).timeout(const Duration(seconds: 45));
      } catch (_) {
        response = await _dio.get('/api/products', queryParameters: {'store_id': targetStoreId, 'limit': 10000}).timeout(const Duration(seconds: 45));
      }

      if (response != null && response.statusCode == 200 && response.data != null) {
        dynamic raw = response.data;
        List<dynamic> items = [];
        if (raw is List) {
          items = raw;
        } else if (raw is Map && raw['products'] is List) {
          items = raw['products'];
        } else if (raw is Map && raw['data'] is List) {
          items = raw['data'];
        } else if (raw is Map && raw['items'] is List) {
          items = raw['items'];
        }

        if (items.isNotEmpty) {
          final serverProds = items
              .where((p) => p is Map)
              .map((p) => Product.fromJson(Map<String, dynamic>.from(p as Map)))
              .where((p) => p.id > 0 && p.id < 100000000 && !(p.id >= 101 && p.id <= 110))
              .where((p) => p.storeId <= 0 || p.storeId == targetStoreId)
              .toList();

          if (serverProds.isNotEmpty) {
            _cachedProducts = serverProds;
            await LocalStorageService().saveProductsCache(targetStoreId, _cachedProducts);
            return _cachedProducts;
          }
        }
      }
    } catch (e) {
      print('Fetch products from gusar.tj error: $e');
    }

    return _cachedProducts;
  }

  // Расчёт следующего 6-значного внутреннего кода (синхронизировано с сервером gusar.tj)
  Future<String> getNextInternalCode({int? storeId}) async {
    final targetStoreId = storeId ?? currentStoreId;
    int localMax = 100000;

    if (_cachedProducts.isEmpty) {
      await getProducts();
    }

    for (final p in _cachedProducts) {
      if (targetStoreId > 0 && p.storeId > 0 && p.storeId != targetStoreId) {
        continue;
      }
      final candidates = <String>[
        if (p.barcode != null && p.barcode!.trim().isNotEmpty)
          ...p.barcode!.split(RegExp(r'[\s,;|]+')),
        if (p.article != null && p.article!.trim().isNotEmpty) p.article!.trim(),
      ];
      for (final rawTok in candidates) {
        final tok = rawTok.trim();
        if (RegExp(r'^[1-8]\d{5}$').hasMatch(tok)) {
          final val = int.tryParse(tok);
          if (val != null && val >= 100000 && val < 999999 && val > localMax) {
            localMax = val;
          }
        }
      }
    }

    int serverMax = 100000;
    if (targetStoreId > 0) {
      try {
        final resp = await _dio
            .get('/api/products/next-internal-code', queryParameters: {'store_id': targetStoreId})
            .timeout(const Duration(seconds: 4));
        if (resp.statusCode == 200 && resp.data is Map) {
          final rawMax = int.tryParse((resp.data as Map)['maxCode']?.toString() ?? '');
          if (rawMax != null && rawMax >= 100000 && rawMax < 999999) {
            serverMax = rawMax;
          }
        }
      } catch (_) {
        // Fallback к локальному расчёту
      }
    }

    final bestMax = serverMax > localMax ? serverMax : localMax;
    return (bestMax + 1).toString().padLeft(6, '0');
  }

  // Расчёт следующего номера PLU для весов (синхронизировано с сервером gusar.tj)
  Future<int> getNextScalePlu({int? storeId}) async {
    final targetStoreId = storeId ?? currentStoreId;
    int maxPlu = 0;

    // 1. Запрашиваем актуальный список весовых товаров с сервера (истинный plu_no из PostgreSQL)
    if (targetStoreId > 0) {
      try {
        final resp = await _dio
            .get('/api/store/$targetStoreId/scales/weighted-products')
            .timeout(const Duration(seconds: 4));
        if (resp.statusCode == 200 && resp.data is Map) {
          final rawList = (resp.data as Map)['products'];
          if (rawList is List) {
            for (final item in rawList) {
              if (item is Map) {
                final pluVal = int.tryParse(item['plu_no']?.toString() ?? '');
                if (pluVal != null && pluVal > maxPlu && pluVal <= 9999) {
                  maxPlu = pluVal;
                }
              }
            }
            if (maxPlu > 0) {
              if (targetStoreId == 2 && maxPlu < 589) maxPlu = 589;
              return maxPlu + 1;
            }
          }
        }
      } catch (_) {
        // Fallback к локальному кэшу при отсутствии сети
      }
    }

    if (_cachedProducts.isEmpty) {
      await getProducts();
    }

    for (var p in _cachedProducts) {
      if (targetStoreId > 0 && p.storeId > 0 && p.storeId != targetStoreId) {
        continue;
      }

      // СТРОГО только весовые товары (кг / isWeighted / pluCode), никогда не берём article штучных товаров!
      final isWeightItem = p.isWeighted || p.unit == 'кг' || (p.pluCode != null && p.pluCode!.isNotEmpty);
      if (!isWeightItem) continue;

      int? cand;
      if (p.pluCode != null && p.pluCode!.isNotEmpty) {
        cand = int.tryParse(p.pluCode!);
      }
      if (cand == null && p.article != null && RegExp(r'^\d{1,4}$').hasMatch(p.article!.trim())) {
        cand = int.tryParse(p.article!.trim());
      }
      if (cand == null && p.barcode != null) {
        final bc = p.barcode!.trim();
        if (RegExp(r'^\d{1,4}$').hasMatch(bc)) {
          cand = int.tryParse(bc);
        } else if ((bc.length == 7 || bc.length == 13) && (bc.startsWith('20') || bc.startsWith('21') || bc.startsWith('00'))) {
          cand = int.tryParse(bc.substring(2, 7));
        }
      }

      if (cand != null && cand > maxPlu && cand <= 9999) {
        maxPlu = cand;
      }
    }

    // Для Мағозаи Арзон (store_id = 2) гарантируем базу не менее 589
    if (targetStoreId == 2 && maxPlu < 589) {
      maxPlu = 589;
    }

    return maxPlu + 1;
  }

  // Количество весовых товаров в каталоге магазина
  int getWeightProductsCount({int? storeId}) {
    final targetStoreId = storeId ?? currentStoreId;
    return _cachedProducts.where((p) {
      if (targetStoreId > 0 && p.storeId > 0 && p.storeId != targetStoreId) {
        return false;
      }
      return p.isWeighted || p.unit == 'кг' || (p.pluCode != null && p.pluCode!.isNotEmpty);
    }).length;
  }

  // Поиск товара в базе gusar.tj по штрихкоду
  bool _matchesExactToken(Product p, String cleanLower) {
    if (p.barcode != null && p.barcode!.trim().isNotEmpty) {
      final tokens = p.barcode!
          .split(RegExp(r'[\s,;|]+'))
          .map((t) => t.trim().toLowerCase())
          .where((t) => t.isNotEmpty);
      if (tokens.contains(cleanLower)) return true;
    }
    if (p.article != null && p.article!.trim().toLowerCase() == cleanLower) {
      return true;
    }
    return false;
  }

  Future<Product?> findProductByBarcode(String barcode) async {
    final clean = barcode.trim();
    if (clean.isEmpty) return null;
    final cleanLower = clean.toLowerCase();

    // 1. Поиск в локальном каталоге (с разбором мульти-штрихкодов через запятую)
    if (_cachedProducts.isEmpty) {
      await getProducts();
    }

    for (var p in _cachedProducts) {
      if (_matchesExactToken(p, cleanLower)) {
        return p;
      }
    }

    // 2. Прямой онлайн-поиск в базе gusar.tj
    try {
      final response = await _dio.get('/api/products', queryParameters: {
        'barcode': clean,
        'store_id': currentStoreId,
      }).timeout(const Duration(seconds: 6));

      if (response.statusCode == 200 && response.data != null) {
        dynamic raw = response.data;
        List<dynamic> items = [];
        if (raw is List) {
          items = raw;
        } else if (raw is Map && raw['products'] is List) {
          items = raw['products'];
        } else if (raw is Map && raw['data'] is List) {
          items = raw['data'];
        } else if (raw is Map && raw['id'] != null) {
          final prod = Product.fromJson(raw as Map<String, dynamic>);
          _addOrUpdateCachedProduct(prod);
          return prod;
        }

        final parsed = items
            .whereType<Map>()
            .map((m) => Product.fromJson(Map<String, dynamic>.from(m)))
            .toList();
        if (parsed.isNotEmpty) {
          final exact = parsed.firstWhere(
            (p) => _matchesExactToken(p, cleanLower),
            orElse: () => parsed.first,
          );
          _addOrUpdateCachedProduct(exact);
          return exact;
        }
      }
    } catch (_) {}

    return null;
  }

  // Поиск товаров по названию или штрихкоду
  Future<List<Product>> searchProducts(String query) async {
    final clean = query.trim().toLowerCase();
    if (_cachedProducts.isEmpty) {
      await getProducts();
    }
    if (clean.isEmpty) return _cachedProducts;

    final localMatches = _cachedProducts.where((p) {
      final nameMatches = p.name.toLowerCase().contains(clean);
      final barcodeMatches = p.barcode != null && p.barcode!.contains(clean);
      return nameMatches || barcodeMatches;
    }).toList();

    if (localMatches.isNotEmpty) return localMatches;

    // Если локально не найдено, пробуем онлайн поиск на сервере gusar.tj
    try {
      final response = await _dio.get('/api/products', queryParameters: {
        'search': clean,
        'store_id': currentStoreId,
      }).timeout(const Duration(seconds: 6));

      if (response.statusCode == 200 && response.data != null) {
        dynamic raw = response.data;
        List<dynamic> items = [];
        if (raw is List) {
          items = raw;
        } else if (raw is Map && raw['products'] is List) {
          items = raw['products'];
        } else if (raw is Map && raw['data'] is List) {
          items = raw['data'];
        }

        if (items.isNotEmpty) {
          final serverMatches = items.map((p) => Product.fromJson(p as Map<String, dynamic>)).toList();
          for (var p in serverMatches) {
            _addOrUpdateCachedProduct(p);
          }
          return serverMatches;
        }
      }
    } catch (_) {}

    return [];
  }

  void _addOrUpdateCachedProduct(Product prod) async {
    final idx = _cachedProducts.indexWhere((p) => p.id == prod.id || (p.barcode != null && p.barcode == prod.barcode));
    if (idx >= 0) {
      _cachedProducts[idx] = prod;
    } else {
      _cachedProducts.add(prod);
    }
    await LocalStorageService().saveProductsCache(currentStoreId, _cachedProducts);
  }

  // Поиск товара напрямую на сервере gusar.tj для получения подтверждённого серверного ID
  Future<Product?> searchProductOnServer(String barcodeOrQuery) async {
    final clean = barcodeOrQuery.trim();
    if (clean.isEmpty) return null;

    final isBarcode = RegExp(r'^\d{6,14}$').hasMatch(clean);

    // 1. Сначала пробуем поиск по параметру barcode, если это цифры
    if (isBarcode) {
      try {
        final resp = await _dio.get('/api/products', queryParameters: {
          'barcode': clean,
          'store_id': currentStoreId,
          'limit': 5,
        }).timeout(const Duration(seconds: 20));

        if (resp.statusCode == 200 && resp.data != null) {
          final found = _parseProductListResponse(resp.data, clean, isStrictBarcode: true);
          if (found != null) return found;
        }
      } catch (_) {}
    }

    // 2. Общий поиск по строке (search / q)
    try {
      final response = await _dio.get('/api/products', queryParameters: {
        'search': clean,
        'store_id': currentStoreId,
        'limit': 15,
      }).timeout(const Duration(seconds: 25));

      if (response.statusCode == 200 && response.data != null) {
        final found = _parseProductListResponse(response.data, clean, isStrictBarcode: isBarcode);
        if (found != null) return found;
      }
    } catch (_) {}

    return null;
  }

  Product? _parseProductListResponse(dynamic raw, String query, {bool isStrictBarcode = false}) {
    List<dynamic> items = [];
    if (raw is List) {
      items = raw;
    } else if (raw is Map) {
      if (raw['products'] is List) items = raw['products'];
      else if (raw['data'] is List) items = raw['data'];
      else if (raw['items'] is List) items = raw['items'];
    }

    final lowerQuery = query.toLowerCase();

    // Проход 1: Точное совпадение по штрихкоду
    for (final item in items) {
      if (item is Map) {
        final map = Map<String, dynamic>.from(item);
        final p = Product.fromJson(map);
        if (p.id > 0 && p.id < 100000000 && !(p.id >= 101 && p.id <= 110)) {
          final bc = (p.barcode ?? '').toLowerCase();
          if (bc == lowerQuery || bc.split(',').map((e) => e.trim()).contains(lowerQuery)) {
            _addOrUpdateCachedProduct(p);
            return p;
          }
        }
      }
    }

    if (isStrictBarcode) return null;

    // Проход 2: Совпадение по названию
    for (final item in items) {
      if (item is Map) {
        final map = Map<String, dynamic>.from(item);
        final p = Product.fromJson(map);
        if (p.id > 0 && p.id < 100000000 && !(p.id >= 101 && p.id <= 110)) {
          final pName = p.name.toLowerCase();
          if (pName == lowerQuery || (lowerQuery.length > 3 && pName.contains(lowerQuery))) {
            _addOrUpdateCachedProduct(p);
            return p;
          }
        }
      }
    }

    // Проход 3: Первый валидный товар из выборки
    for (final item in items) {
      if (item is Map) {
        final map = Map<String, dynamic>.from(item);
        final p = Product.fromJson(map);
        if (p.id > 0 && p.id < 100000000 && !(p.id >= 101 && p.id <= 110)) {
          _addOrUpdateCachedProduct(p);
          return p;
        }
      }
    }

    return null;
  }

  // 3. Создание нового товара прямо из приёмки или экрана добавления товара
  Future<Product?> createProduct({
    required String name,
    required String barcode,
    required double price,
    double? wholesalePrice,
    required double costPrice,
    int? categoryId,
    String? category,
    ProductType productType = ProductType.barcode,
    String unit = 'шт',
    String? pluCode,
    String? localImagePath,
    String? imageUrl,
    bool allowLocalFallback = true,
  }) async {
    final cleanBarcode = barcode.trim();
    Product? created;
    lastCreateProductError = null;
    bool serverRejectedHard = false;

    String? base64Image;
    if (localImagePath != null && localImagePath.isNotEmpty) {
      try {
        final f = File(localImagePath);
        if (f.existsSync()) {
          // Гарантируем сжатие до <= 40 КБ перед конвертацией в base64 и отправкой на сервер
          final compressedFile = await ImageUtils.compressFileToMaxKb(f, maxKb: 40);
          final bytes = await compressedFile.readAsBytes();
          base64Image = 'data:image/jpeg;base64,${base64Encode(bytes)}';
        }
      } catch (_) {}
    }

    try {
      final isWeight = productType == ProductType.weight || unit == 'кг';
      final effectiveStoreId = jwtLockedStoreId ?? currentStoreId;
      final response = await _dio.post('/api/products', data: {
        'name': name.trim(),
        'barcode': cleanBarcode,
        'article': (isWeight && pluCode != null && pluCode.isNotEmpty)
            ? pluCode
            : (RegExp(r'^\d{1,6}$').hasMatch(cleanBarcode) ? cleanBarcode : null),
        'is_weighted': isWeight,
        'price': price,
        if (wholesalePrice != null && wholesalePrice > 0) 'wholesale_price': wholesalePrice,
        'cost_price': costPrice,
        if (categoryId != null && categoryId > 0) 'category_id': categoryId,
        'category': category ?? 'Продукты',
        'store_id': effectiveStoreId,
        'storeId': effectiveStoreId,
        'stock_quantity': 0,
        'product_type': productType.idName,
        'unit': unit,
        if (pluCode != null && pluCode.isNotEmpty) 'plu_code': pluCode,
        if (imageUrl != null && imageUrl.isNotEmpty) 'image_url': imageUrl,
        if (base64Image != null) 'imageBase64': base64Image,
      }).timeout(const Duration(seconds: 25));

      if (response.statusCode == 200 || response.statusCode == 201) {
        dynamic data = response.data;
        if (data is Map<String, dynamic>) {
          if (data['data'] is Map<String, dynamic>) {
            created = Product.fromJson(data['data'] as Map<String, dynamic>);
          } else if (data['product'] is Map<String, dynamic>) {
            created = Product.fromJson(data['product'] as Map<String, dynamic>);
          } else {
            created = Product.fromJson(data);
          }
        }

        // Если к товару было прикреплено фото, гарантированно загружаем его на сервер через PATCH /api/products/:id/image
        if (created != null && localImagePath != null && File(localImagePath).existsSync()) {
          try {
            final uploaded = await uploadProductImage(created.id, localImagePath);
            if (uploaded != null) {
              created = uploaded;
            }
          } catch (_) {}
        }
      }
    } on DioException catch (dioErr) {
      final code = dioErr.response?.statusCode;
      final respData = dioErr.response?.data;
      final serverMsg = (respData is Map)
          ? (respData['error'] ?? respData['message'])?.toString()
          : null;
      if (code != null && code >= 400 && code < 500) {
        // Сервер явно отклонил запрос (403 доступ, 409 дубликат штрихкода, 400 валидация) — ЗАПРЕЩЕНО создавать фейковый локальный ID!
        serverRejectedHard = true;
        lastCreateProductError = serverMsg ?? 'Сервер отклонил создание товара (HTTP $code)';
      } else {
        lastCreateProductError = serverMsg ?? dioErr.message ?? 'Ошибка сети при создании товара';
      }
      print('Create product on gusar.tj server DioException ($code): $lastCreateProductError');
    } catch (e) {
      lastCreateProductError = e.toString();
      print('Create product on gusar.tj server error: $e');
    }

    // Локальный fallback разрешён ТОЛЬКО при отсутствии интернета (никогда при отказе сервера 4xx!)
    if (created == null && allowLocalFallback && !serverRejectedHard) {
      created = Product(
        id: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        storeId: currentStoreId,
        name: name.trim(),
        barcode: cleanBarcode.isNotEmpty ? cleanBarcode : null,
        price: price,
        wholesalePrice: wholesalePrice,
        costPrice: costPrice,
        stockQuantity: 0,
        category: category ?? 'Продукты',
        productType: productType,
        unit: unit,
        pluCode: pluCode,
        localImagePath: localImagePath,
        imageUrl: imageUrl,
      );
    }

    if (created != null) {
      _addOrUpdateCachedProduct(created);
    }
    return created;
  }

  // 4.1 Обновление данных существующего товара в базе gusar.tj (PUT /api/products/:id)
  // При сетевом сбое ставит изменение в локальную очередь для повторной отправки.
  Future<Product?> updateProduct(Product product, {bool enqueueOnNetworkError = true}) async {
    final idx = _cachedProducts.indexWhere((p) => p.id == product.id);
    Product? updated;
    lastUpdateProductError = null;
    lastUpdateProductWasNetworkError = false;

    final payload = <String, dynamic>{
      'name': product.name.trim(),
      'price': product.price,
      'cost_price': product.costPrice,
      if (product.wholesalePrice != null && product.wholesalePrice! > 0) 'wholesale_price': product.wholesalePrice,
      if (product.barcode != null && product.barcode!.isNotEmpty) 'barcode': product.barcode!.trim(),
      'category': product.category ?? 'Продукты',
      'unit': product.unit,
      'product_type': product.productType.idName,
      if (product.pluCode != null && product.pluCode!.isNotEmpty) 'plu_code': product.pluCode,
      'store_id': currentStoreId,
      'storeId': currentStoreId,
    };

    try {
      Response response;
      try {
        response = await _dio.put(
          '/api/products/${product.id}',
          data: payload,
        ).timeout(const Duration(seconds: 25));
      } on DioException catch (dioErr) {
        if (dioErr.response?.statusCode == 401 && await _trySilentReLogin()) {
          response = await _dio.put(
            '/api/products/${product.id}',
            data: payload,
          ).timeout(const Duration(seconds: 25));
        } else {
          rethrow;
        }
      }

      if (response.statusCode == 200 || response.statusCode == 201) {
        final data = response.data;
        if (data is Map<String, dynamic>) {
          if (data['data'] is Map<String, dynamic>) {
            updated = Product.fromJson(data['data'] as Map<String, dynamic>);
          } else if (data['product'] is Map<String, dynamic>) {
            updated = Product.fromJson(data['product'] as Map<String, dynamic>);
          }
        }
      } else {
        lastUpdateProductError = 'HTTP ${response.statusCode}';
      }
    } on DioException catch (dioErr) {
      final code = dioErr.response?.statusCode;
      final respData = dioErr.response?.data;
      final serverMsg = (respData is Map)
          ? (respData['error'] ?? respData['message'])?.toString()
          : null;
      final bool isNetwork = code == null || code >= 500 || code == 408 || code == 429;
      lastUpdateProductWasNetworkError = isNetwork;
      lastUpdateProductError = serverMsg ??
          (code != null ? 'Ошибка сервера (HTTP $code)' : (dioErr.message ?? 'Ошибка сети'));
      if (isNetwork && enqueueOnNetworkError) {
        await _enqueuePendingProductUpdate(product.id, payload);
      }
      print('Update product on gusar.tj error ($code): $lastUpdateProductError');
    } catch (e) {
      lastUpdateProductWasNetworkError = true;
      lastUpdateProductError = e.toString();
      if (enqueueOnNetworkError) {
        await _enqueuePendingProductUpdate(product.id, payload);
      }
      print('Update product on gusar.tj error: $e');
    }

    updated ??= product;
    if (idx >= 0) {
      // Сохраняем фото если сервер вернул пустой url
      if ((updated.imageUrl == null || updated.imageUrl!.isEmpty) && _cachedProducts[idx].imageUrl != null) {
        updated = updated.copyWith(
          imageUrl: _cachedProducts[idx].imageUrl,
          localImagePath: _cachedProducts[idx].localImagePath,
        );
      }
    }
    _addOrUpdateCachedProduct(updated);
    return updated;
  }

  Future<void> _enqueuePendingProductUpdate(int productId, Map<String, dynamic> payload) async {
    if (productId <= 0 || productId >= 100000000) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_pendingProductQueueKey);
      final Map<String, dynamic> queue = (raw != null && raw.isNotEmpty)
          ? Map<String, dynamic>.from(jsonDecode(raw) as Map)
          : <String, dynamic>{};
      queue['$currentStoreId::$productId'] = {
        'product_id': productId,
        'store_id': currentStoreId,
        'payload': payload,
        'updated_at': DateTime.now().toIso8601String(),
      };
      await prefs.setString(_pendingProductQueueKey, jsonEncode(queue));
    } catch (e) {
      print('_enqueuePendingProductUpdate warning: $e');
    }
  }

  /// Повторно отправляет все накопленные офлайн-изменения товаров на сервер gusar.tj
  Future<int> flushPendingProductUpdates() async {
    int flushed = 0;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_pendingProductQueueKey);
      if (raw == null || raw.isEmpty) return 0;
      final Map<String, dynamic> queue = Map<String, dynamic>.from(jsonDecode(raw) as Map);
      if (queue.isEmpty) return 0;

      final keys = queue.keys.toList();
      for (final k in keys) {
        final entry = queue[k];
        if (entry is! Map) {
          queue.remove(k);
          continue;
        }
        final pid = int.tryParse(entry['product_id']?.toString() ?? '') ?? 0;
        final payload = entry['payload'];
        if (pid <= 0 || payload is! Map) {
          queue.remove(k);
          continue;
        }
        try {
          final resp = await _dio.put(
            '/api/products/$pid',
            data: Map<String, dynamic>.from(payload),
          ).timeout(const Duration(seconds: 15));
          if (resp.statusCode == 200 || resp.statusCode == 201) {
            queue.remove(k);
            flushed++;
          }
        } on DioException catch (dioErr) {
          final code = dioErr.response?.statusCode;
          // 400/403/404 не повторяем бесконечно — сервер отклонил изменение
          if (code != null && code >= 400 && code < 500 && code != 401 && code != 408 && code != 429) {
            print('flushPendingProductUpdates rejected ($code) for #$pid: ${dioErr.response?.data}');
            queue.remove(k);
          }
        } catch (e) {
          print('flushPendingProductUpdates network warning (#$pid): $e');
        }
      }
      await prefs.setString(_pendingProductQueueKey, jsonEncode(queue));
    } catch (e) {
      print('flushPendingProductUpdates warning: $e');
    }
    return flushed;
  }

  // 4.2 Загрузка фото товара на сервер gusar.tj в формате Base64 (PATCH /api/products/:id/image)
  Future<Product?> uploadProductImage(int productId, String imagePath) async {
    final idx = _cachedProducts.indexWhere((p) => p.id == productId);
    Product? updatedProd;

    try {
      final f = File(imagePath);
      if (!f.existsSync()) return null;

      // Гарантируем сжатие до <= 40 КБ перед отправкой на сервер
      final compressedFile = await ImageUtils.compressFileToMaxKb(f, maxKb: 40);
      final bytes = await compressedFile.readAsBytes();
      final base64Image = 'data:image/jpeg;base64,${base64Encode(bytes)}';

      Response? response;
      // 1. Основной маршрут загрузки фото товара gusar.tj (PATCH /api/products/:id/image)
      try {
        response = await _dio.patch(
          '/api/products/$productId/image',
          data: {'imageBase64': base64Image},
        ).timeout(const Duration(seconds: 20));
      } catch (_) {
        // 2. Запасной маршрут через quick-update админки gusar.tj
        try {
          response = await _dio.patch(
            '/api/admin/products/$productId/quick-update',
            data: {'imageBase64': base64Image},
          ).timeout(const Duration(seconds: 15));
        } catch (_) {}
      }

      if (response != null && (response.statusCode == 200 || response.statusCode == 201) && response.data != null) {
        dynamic serverUrl = response.data['image_url'] ??
            response.data['url'] ??
            response.data['image'] ??
            response.data['imageBase64'] ??
            response.data['product']?['image_url'] ??
            response.data['product']?['image'];
        String? finalImageUrl;
        if (serverUrl != null && serverUrl.toString().trim().isNotEmpty && serverUrl.toString().trim() != 'null') {
          String s = serverUrl.toString().trim();
          if (s.startsWith('/')) {
            finalImageUrl = 'https://gusar.tj$s';
          } else if (s.startsWith('uploads/') || s.startsWith('images/')) {
            finalImageUrl = 'https://gusar.tj/$s';
          } else {
            finalImageUrl = s;
          }
        } else {
          finalImageUrl = base64Image;
        }

        if (idx >= 0) {
          updatedProd = _cachedProducts[idx].copyWith(
            imageUrl: finalImageUrl,
            localImagePath: imagePath,
          );
        } else {
          updatedProd = Product(
            id: productId,
            storeId: currentStoreId,
            name: 'Товар #$productId',
            price: 0.0,
            imageUrl: finalImageUrl,
            localImagePath: imagePath,
          );
        }
      }
    } catch (e) {
      print('Upload product photo to server error: $e');
    }

    if (updatedProd == null && idx >= 0) {
      updatedProd = _cachedProducts[idx].copyWith(
        imageUrl: _cachedProducts[idx].imageUrl ?? imagePath,
        localImagePath: imagePath,
      );
    }

    if (updatedProd != null) {
      _addOrUpdateCachedProduct(updatedProd);
    }

    return updatedProd;
  }

  List<Supplier> _cachedSuppliers = [];
  List<Supplier> get cachedSuppliers => _cachedSuppliers;

  // 4. Получение актуального списка контрагентов из базы gusar.tj
  Future<List<Supplier>> getSuppliers({bool forceRefresh = false}) async {
    final prefs = await SharedPreferences.getInstance();

    if (!forceRefresh && _cachedSuppliers.isNotEmpty) {
      return _cachedSuppliers;
    }

    final localJson = prefs.getString('cached_suppliers_list');
    if (localJson != null && _cachedSuppliers.isEmpty) {
      try {
        final list = jsonDecode(localJson) as List;
        final sups = list
            .map((s) => Supplier.fromJson(s as Map<String, dynamic>))
            .where((s) => s.id > 0 && s.id < 1000000)
            .toList();
        if (sups.isNotEmpty) {
          _cachedSuppliers = sups;
          if (!forceRefresh) {
            return _cachedSuppliers;
          }
        }
      } catch (_) {}
    }

    // Пробуем эндпоинты gusar.tj по очереди
    final endpointsToTry = [
      {'path': '/api/suppliers', 'params': {'store_id': currentStoreId}},
      {'path': '/api/suppliers', 'params': <String, dynamic>{}},
      {'path': '/api/purchases/suppliers', 'params': <String, dynamic>{}},
      {'path': '/api/contractors', 'params': <String, dynamic>{}},
      {'path': '/api/admin/suppliers', 'params': <String, dynamic>{}},
    ];

    for (var ep in endpointsToTry) {
      try {
        final path = ep['path'] as String;
        final params = ep['params'] as Map<String, dynamic>;

        Response? response;
        try {
          response = await _dio.get(
            path,
            queryParameters: params.isNotEmpty ? params : null,
          ).timeout(const Duration(seconds: 20));
        } on DioException catch (dioErr) {
          if (dioErr.response?.statusCode == 401) {
            final ok = await _trySilentReLogin();
            if (ok) {
              response = await _dio.get(
                path,
                queryParameters: params.isNotEmpty ? params : null,
              ).timeout(const Duration(seconds: 20));
            }
          }
        }

        if (response != null && response.statusCode == 200 && response.data != null) {
          dynamic raw = response.data;
          List<dynamic> items = [];

          if (raw is List) {
            items = raw;
          } else if (raw is Map) {
            if (raw['suppliers'] is List) {
              items = raw['suppliers'];
            } else if (raw['contractors'] is List) {
              items = raw['contractors'];
            } else if (raw['data'] is List) {
              items = raw['data'];
            } else if (raw['data'] is Map && raw['data']['suppliers'] is List) {
              items = raw['data']['suppliers'];
            } else if (raw['data'] is Map && raw['data']['data'] is List) {
              items = raw['data']['data'];
            } else if (raw['items'] is List) {
              items = raw['items'];
            } else if (raw['result'] is List) {
              items = raw['result'];
            }
          }

          if (items.isNotEmpty) {
            final parsed = items
                .where((s) => s is Map)
                .map((s) => Supplier.fromJson(Map<String, dynamic>.from(s as Map)))
                .where((s) => s.id > 0 && s.id < 1000000 && s.name.trim().isNotEmpty)
                .toList();

            if (parsed.isNotEmpty) {
              _cachedSuppliers = parsed;
              await prefs.setString(
                'cached_suppliers_list',
                jsonEncode(_cachedSuppliers.map((s) => s.toJson()).toList()),
              );
              return _cachedSuppliers;
            }
          }
        }
      } catch (e) {
        // Пробуем следующий эндпоинт
      }
    }

    return _cachedSuppliers;
  }

  // Поиск контрагентов по названию, телефону или ИНН
  Future<List<Supplier>> searchSuppliers(String query) async {
    final clean = query.trim().toLowerCase();
    if (_cachedSuppliers.isEmpty) {
      await getSuppliers();
    }
    if (clean.isEmpty) return _cachedSuppliers;

    final matches = _cachedSuppliers.where((s) {
      final nameM = s.name.toLowerCase().contains(clean);
      final innM = s.inn != null && s.inn!.contains(clean);
      final contactM = s.contact != null && s.contact!.toLowerCase().contains(clean);
      return nameM || innM || contactM;
    }).toList();

    return matches;
  }

  // Получение накладных конкретного поставщика из базы gusar.tj (отсортированных от новых к старым)
  Future<List<Map<String, dynamic>>> fetchSupplierPurchases(int supplierId, {int? storeId}) async {
    final sId = storeId ?? currentStoreId;
    if (authToken == null || authToken!.isEmpty || authToken!.startsWith('session_')) {
      await _trySilentReLogin();
    }
    try {
      Response? response;
      try {
        response = await _dio.get(
          '/api/purchases',
          queryParameters: {
            'supplier_id': supplierId,
            if (sId > 0) 'store_id': sId,
            'limit': 200,
          },
        ).timeout(const Duration(seconds: 15));
      } on DioException catch (dioErr) {
        if (dioErr.response?.statusCode == 401) {
          final ok = await _trySilentReLogin();
          if (ok) {
            response = await _dio.get(
              '/api/purchases',
              queryParameters: {
                'supplier_id': supplierId,
                if (sId > 0) 'store_id': sId,
                'limit': 200,
              },
            ).timeout(const Duration(seconds: 15));
          }
        }
      }

      if (response != null && response.statusCode == 200 && response.data != null) {
        dynamic raw = response.data;
        List<dynamic> items = [];
        if (raw is List) {
          items = raw;
        } else if (raw is Map && raw['purchases'] is List) {
          items = raw['purchases'];
        } else if (raw is Map && raw['data'] is List) {
          items = raw['data'];
        }

        var list = items
            .where((item) => item is Map)
            .map((item) => Map<String, dynamic>.from(item as Map))
            .where((p) {
              final pSupId = p['supplier_id'] is int ? p['supplier_id'] as int : int.tryParse(p['supplier_id']?.toString() ?? '');
              if (pSupId != null && pSupId > 0) {
                return pSupId == supplierId;
              }
              return true;
            })
            .toList();

        // Сортируем: сверху самые последние/свежие, снизу более ранние
        list.sort((a, b) {
          final dateA = DateTime.tryParse(a['purchase_date']?.toString() ?? a['date']?.toString() ?? a['created_at']?.toString() ?? '') ?? DateTime(2000);
          final dateB = DateTime.tryParse(b['purchase_date']?.toString() ?? b['date']?.toString() ?? b['created_at']?.toString() ?? '') ?? DateTime(2000);
          return dateB.compareTo(dateA);
        });

        return list;
      }
    } catch (e) {
      print('fetchSupplierPurchases error: $e');
    }
    return [];
  }

  // Проведение оплаты поставщику в базе gusar.tj (как на сайте)
  Future<Map<String, dynamic>> paySupplierDebt({
    required int supplierId,
    int? purchaseId,
    required double amount,
    String source = 'cash_drawer',
    String? notes,
    String? receiptPhotoPath,
  }) async {
    if (amount <= 0) {
      return {'success': false, 'message': 'Сумма оплаты должна быть больше 0'};
    }

    // Приводим источник к формату gusar.tj API
    String mappedSource = source;
    if (source == 'cash') {
      mappedSource = 'cash_drawer';
    } else if (source == 'safe') {
      mappedSource = 'owner_pocket';
    } else if (source == 'bank') {
      mappedSource = 'bank';
    } else if (source != 'cash_drawer' && source != 'owner_pocket') {
      mappedSource = 'cash_drawer';
    }

    String? base64Receipt;
    if (receiptPhotoPath != null && receiptPhotoPath.isNotEmpty) {
      final f = File(receiptPhotoPath);
      if (f.existsSync()) {
        try {
          final compressed = await ImageUtils.compressFileToMaxKb(f, maxKb: 50);
          final bytes = await compressed.readAsBytes();
          base64Receipt = 'data:image/jpeg;base64,${base64Encode(bytes)}';
        } catch (_) {}
      }
    }

    final payload = {
      'amount': double.parse(amount.toStringAsFixed(2)),
      'source': mappedSource,
      'payment_source': mappedSource,
      'store_id': currentStoreId,
      if (notes != null && notes.trim().isNotEmpty) 'notes': notes.trim(),
      if (base64Receipt != null) 'receipt_base64': base64Receipt,
      if (base64Receipt != null) 'receipt_photo': base64Receipt,
    };

    // 1. Оплата по конкретной накладной
    if (purchaseId != null && purchaseId > 0) {
      try {
        final resp = await _dio.post(
          '/api/purchases/$purchaseId/pay-debt',
          data: payload,
        ).timeout(const Duration(seconds: 30));

        if (resp.statusCode == 200 || resp.statusCode == 201) {
          await getSuppliers(forceRefresh: true);
          return {
            'success': true,
            'message': 'Оплата накладной №$purchaseId на сумму ${amount.toStringAsFixed(2)} TJS успешно проведена!',
          };
        }
      } on DioException catch (dioErr) {
        if (dioErr.response?.statusCode == 403) {
          return {
            'success': false,
            'message': 'Доступ запрещён (403): ваша учётная запись (роль Кассир) не имеет прав на списание долгов поставщикам в gusar.tj. Требуются права Администратора или Менеджера.',
          };
        }
        if (dioErr.type == DioExceptionType.connectionTimeout || dioErr.type == DioExceptionType.receiveTimeout) {
          return {
            'success': false,
            'message': 'Превышено время ожидания ответа сервера gusar.tj (таймаут). Проверьте интернет-соединение.',
          };
        }
        final serverMsg = dioErr.response?.data?['error'] ?? dioErr.response?.data?['message'];
        return {
          'success': false,
          'message': serverMsg?.toString() ?? 'Ошибка при списании долга по накладной: ${dioErr.message}',
        };
      } catch (e) {
        return {'success': false, 'message': 'Ошибка при списании долга: $e'};
      }
    }

    // 2. Общая выплата поставщику (распределяем по накладным поставщика с остатком долга)
    try {
      final purchases = await fetchSupplierPurchases(supplierId);
      final unpaidPurchases = purchases.where((p) {
        final debt = (p['debt_amount'] is num
            ? (p['debt_amount'] as num).toDouble()
            : double.tryParse(p['debt_amount']?.toString() ?? '0') ?? 0.0);
        final rem = (p['remaining_amount'] is num
            ? (p['remaining_amount'] as num).toDouble()
            : double.tryParse(p['remaining_amount']?.toString() ?? '0') ?? 0.0);
        final status = (p['payment_status'] ?? '').toString().toLowerCase();
        return debt > 0.01 || rem > 0.01 || status == 'debt' || status == 'partial';
      }).toList();

      if (unpaidPurchases.isNotEmpty) {
        // Сортируем от самых старых к новым (хронологическое погашение задолженности)
        unpaidPurchases.sort((a, b) {
          final dateA = DateTime.tryParse(a['purchase_date']?.toString() ?? a['date']?.toString() ?? a['created_at']?.toString() ?? '') ?? DateTime(2000);
          final dateB = DateTime.tryParse(b['purchase_date']?.toString() ?? b['date']?.toString() ?? b['created_at']?.toString() ?? '') ?? DateTime(2000);
          return dateA.compareTo(dateB);
        });

        double remainingToPay = amount;
        int paidCount = 0;

        for (final p in unpaidPurchases) {
          if (remainingToPay <= 0.009) break;
          final pId = p['id'] is int ? p['id'] as int : int.tryParse(p['id']?.toString() ?? '0') ?? 0;
          if (pId <= 0) continue;

          final debt = (p['debt_amount'] is num
              ? (p['debt_amount'] as num).toDouble()
              : double.tryParse(p['debt_amount']?.toString() ?? '0') ?? 0.0);
          final rem = (p['remaining_amount'] is num
              ? (p['remaining_amount'] as num).toDouble()
              : double.tryParse(p['remaining_amount']?.toString() ?? '0') ?? 0.0);
          final curDebt = debt > 0 ? debt : (rem > 0 ? rem : remainingToPay);
          final allocAmount = remainingToPay >= curDebt ? curDebt : remainingToPay;

          final pPayload = Map<String, dynamic>.from(payload);
          pPayload['amount'] = double.parse(allocAmount.toStringAsFixed(2));

          try {
            final resp = await _dio.post('/api/purchases/$pId/pay-debt', data: pPayload).timeout(const Duration(seconds: 25));
            if (resp.statusCode == 200 || resp.statusCode == 201) {
              remainingToPay -= allocAmount;
              paidCount++;
            }
          } on DioException catch (dioErr) {
            if (dioErr.response?.statusCode == 403) {
              return {
                'success': false,
                'message': 'Доступ запрещён (403): роль вашей учетной записи (Кассир) не имеет прав на списание долгов поставщикам. Требуются права Администратора или Менеджера.',
              };
            }
            break;
          }
        }

        if (paidCount > 0) {
          await getSuppliers(forceRefresh: true);
          return {
            'success': true,
            'message': 'Оплата на сумму ${amount.toStringAsFixed(2)} TJS успешно распределена и проведена по накладным ($paidCount шт.)!',
          };
        }
      }
    } catch (e) {
      print('Auto-allocate debt error: $e');
    }

    // 3. Прямая выплата поставщику через API gusar.tj (POST /api/suppliers/:id/pay)
    try {
      final resp = await _dio.post(
        '/api/suppliers/$supplierId/pay',
        data: {
          'amount': double.parse(amount.toStringAsFixed(2)),
          'source': mappedSource,
          'store_id': currentStoreId,
          if (notes != null && notes.trim().isNotEmpty) 'notes': notes.trim(),
        },
      ).timeout(const Duration(seconds: 25));

      if (resp.statusCode == 200 || resp.statusCode == 201) {
        await getSuppliers(forceRefresh: true);
        return {
          'success': true,
          'message': 'Оплата поставщику на сумму ${amount.toStringAsFixed(2)} TJS успешно списана в базе gusar.tj!',
        };
      }
    } on DioException catch (dioErr) {
      if (dioErr.response?.statusCode == 403) {
        return {
          'success': false,
          'message': 'Доступ запрещён (403): учетная запись не имеет прав на списание долгов поставщикам. Требуются права Администратора или Менеджера.',
        };
      }
      // Запасной маршрут через v2/counterparties/payment
      try {
        final resp = await _dio.post(
          '/api/v2/counterparties/payment',
          data: {
            'supplier_id': supplierId,
            ...payload,
          },
        ).timeout(const Duration(seconds: 20));

        if (resp.statusCode == 200 || resp.statusCode == 201) {
          await getSuppliers(forceRefresh: true);
          return {
            'success': true,
            'message': 'Оплата поставщику на сумму ${amount.toStringAsFixed(2)} TJS зафиксирована в базе!',
          };
        }
      } catch (_) {}
    } catch (_) {}

    return {
      'success': false,
      'message': 'Не удалось провести оплату поставщику на сервере gusar.tj. Проверьте права доступа.',
    };
  }

  // 5. Создание нового контрагента в базе магазина на сервере gusar.tj (с защитой от дубликатов)
  Future<Supplier?> createSupplier(String name, {String? contact, String? address, String? inn}) async {
    final cleanName = name.trim();
    if (cleanName.isEmpty) return null;

    // ПРАВИЛО ДУБЛИКАТОВ: если контрагент с таким именем или ИНН уже есть в базе магазина — возвращаем существующего
    if (_cachedSuppliers.isEmpty) {
      await getSuppliers();
    }
    final cleanSimple = cleanName.toLowerCase().replaceAll(RegExp(r'["«»„“\s]+'), '');
    final cleanInn = inn?.replaceAll(RegExp(r'\D'), '').trim();
    for (final s in _cachedSuppliers) {
      final sSimple = s.name.toLowerCase().replaceAll(RegExp(r'["«»„“\s]+'), '');
      final sInn = s.inn?.replaceAll(RegExp(r'\D'), '').trim();
      if (sSimple.isNotEmpty && sSimple == cleanSimple) {
        return s; // Уже существует по названию — возвращаем имеющегося!
      }
      if (cleanInn != null && cleanInn.isNotEmpty && sInn != null && sInn.isNotEmpty && cleanInn == sInn) {
        return s; // Уже существует по ИНН — возвращаем имеющегося!
      }
    }

    Supplier? created;
    try {
      final cleanContact = contact?.trim();
      final cleanAddress = address?.trim();
      final cleanInn = inn?.trim();
      final response = await _dio.post('/api/suppliers', data: {
        'name': cleanName,
        if (cleanContact != null && cleanContact.isNotEmpty) 'contact': cleanContact,
        if (cleanAddress != null && cleanAddress.isNotEmpty) 'address': cleanAddress,
        if (cleanInn != null && cleanInn.isNotEmpty) 'inn': cleanInn,
        'store_id': currentStoreId,
      }).timeout(const Duration(seconds: 15));

      if (response.statusCode == 200 || response.statusCode == 201) {
        final data = response.data is Map ? (response.data['supplier'] ?? response.data['data'] ?? response.data) : response.data;
        if (data is Map<String, dynamic>) {
          final parsed = Supplier.fromJson(data);
          if (parsed.id > 0 && parsed.id < 1000000) {
            created = parsed;
          }
        }
      }
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        final relogOk = await _trySilentReLogin();
        if (relogOk) {
          return createSupplier(name, contact: contact, address: address, inn: inn);
        }
      } else if (e.response?.statusCode == 409) {
        // Контрагент уже существует на сервере — обновляем кэш с сервера и возвращаем его
        final refreshed = await getSuppliers(forceRefresh: true);
        for (final s in refreshed) {
          final sSimple = s.name.toLowerCase().replaceAll(RegExp(r'["«»„“\s]+'), '');
          if (sSimple.isNotEmpty && sSimple == cleanSimple) {
            return s;
          }
        }
      }
    } catch (e) {
      print('Create supplier server error: $e');
    }

    // Кэшируем только реальные валидные серверные ID (защита от Foreign Key Violations)
    if (created != null && created.id > 0 && created.id < 1000000) {
      _cachedSuppliers.removeWhere((s) => s.id == created!.id || s.name.trim().toLowerCase() == cleanName.toLowerCase());
      _cachedSuppliers.insert(0, created);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('cached_suppliers_list', jsonEncode(_cachedSuppliers.where((s) => s.id > 0 && s.id < 1000000).map((s) => s.toJson()).toList()));
    }

    return created;
  }

  // 6. Проверка на дубликат накладной
  Future<bool> checkInvoiceExists(String invoiceNumber, int? supplierId, {double? totalAmount, String? supplierName}) async {
    final clean = invoiceNumber.trim().toLowerCase();
    if (clean.isEmpty) return false;
    try {
      final response = await _dio.get('/api/purchases', queryParameters: {'store_id': currentStoreId, 'limit': 200});
      dynamic items = response.data;
      if (items is Map && items['purchases'] is List) items = items['purchases'];
      if (items is Map && items['data'] is List) items = items['data'];
      if (response.statusCode == 200 && items is List) {
        String norm(String s) => s.toLowerCase().replaceAll(RegExp(r'["«»„“\s\-\.\,\(\)]+'), '');
        final targetSupNorm = supplierName != null ? norm(supplierName) : '';
        for (var p in items) {
          if (p is! Map) continue;
          final invNum = (p['invoice_number'] ?? p['invoice_no'] ?? p['id'] ?? '').toString().trim().toLowerCase();
          final incNum = (p['incoming_invoice_number'] ?? p['incoming_number'] ?? '').toString().trim().toLowerCase();
          final notes = p['notes']?.toString().trim().toLowerCase() ?? '';
          final pSupId = p['supplier_id'] is int ? p['supplier_id'] as int : int.tryParse(p['supplier_id']?.toString() ?? '');
          final pSupNorm = norm((p['supplier_name'] ?? '').toString());
          final rawTotal = p['total_amount'] ?? p['total'] ?? 0.0;
          final pTotal = (rawTotal is num) ? rawTotal.toDouble() : double.tryParse(rawTotal.toString()) ?? 0.0;

          final sameSupplier = (supplierId != null && pSupId == supplierId) ||
              (targetSupNorm.isNotEmpty && pSupNorm.isNotEmpty && (pSupNorm == targetSupNorm || pSupNorm.contains(targetSupNorm) || targetSupNorm.contains(pSupNorm)));

          if ((invNum == clean && (sameSupplier || supplierId == null)) ||
              (incNum.isNotEmpty && incNum == clean) ||
              (notes.isNotEmpty && notes.contains('№$clean'))) {
            return true;
          }
          if (sameSupplier && totalAmount != null && totalAmount > 0 && (pTotal - totalAmount).abs() < 0.50 && invNum == clean) {
            return true;
          }
        }
      }
      return false;
    } catch (e) {
      return false;
    }
  }

  // 6.1 Получение следующего последовательного системного номера накладной из базы gusar.tj
  // Строго привязано к текущему store_id (из JWT аккаунта) + локальные черновики этого же (store_id, username)
  Future<String> fetchNextSequentialInvoiceNumber({int? storeId, String? excludeDocId}) async {
    int maxNum = 0;
    final targetStoreId = jwtLockedStoreId ?? storeId ?? currentStoreId;
    final activeUser = currentUsername.trim();
    bool gotServerData = false;

    if (authToken == null || authToken!.isEmpty || authToken!.startsWith('session_')) {
      await _trySilentReLogin();
    }

    // 1. Основной быстрый эндпоинт сервера: GET /api/purchases/next-number
    try {
      Response? nextResp;
      try {
        nextResp = await _dio.get(
          '/api/purchases/next-number',
          queryParameters: {'store_id': targetStoreId},
        ).timeout(const Duration(seconds: 6));
      } on DioException catch (dioErr) {
        if (dioErr.response?.statusCode == 401 && await _trySilentReLogin()) {
          nextResp = await _dio.get(
            '/api/purchases/next-number',
            queryParameters: {'store_id': targetStoreId},
          ).timeout(const Duration(seconds: 6));
        }
      }

      if (nextResp != null && nextResp.statusCode == 200 && nextResp.data is Map) {
        final rawNext = nextResp.data['next_number']?.toString() ?? '';
        final srvNext = extractStrictSequentialInvoiceNumber(rawNext);
        final srvMax = int.tryParse(nextResp.data['max_number']?.toString() ?? '');
        if (srvNext != null && srvNext > 0) {
          gotServerData = true;
          maxNum = srvMax != null && srvMax >= 0 ? srvMax : (srvNext - 1);
        }
      }
    } catch (_) {}

    // 2. Fallback на полный список накладных магазина (если сервер ещё не обновлён)
    if (!gotServerData) {
      try {
        Response? response;
        try {
          response = await _dio.get(
            '/api/purchases',
            queryParameters: {'store_id': targetStoreId, 'limit': 500},
          ).timeout(const Duration(seconds: 7));
        } on DioException catch (dioErr) {
          if (dioErr.response?.statusCode == 401 && await _trySilentReLogin()) {
            response = await _dio.get(
              '/api/purchases',
              queryParameters: {'store_id': targetStoreId, 'limit': 500},
            ).timeout(const Duration(seconds: 7));
          }
        }

        if (response != null && response.statusCode == 200 && response.data != null) {
          dynamic items = response.data;
          if (items is Map && items['purchases'] is List) items = items['purchases'];
          if (items is Map && items['data'] is List) items = items['data'];

          if (items is List) {
            gotServerData = true;
            for (var p in items) {
              if (p is! Map) continue;
              final pSid = int.tryParse(p['store_id']?.toString() ?? '');
              if (pSid != null && pSid > 0 && pSid != targetStoreId) continue;

              // Только чистый номер накладной этого магазина (включая аннулированные, чтобы номера не повторялись)
              final inv = (p['invoice_number'] ?? p['invoice_no'] ?? '').toString().trim();
              final exactNum = extractStrictSequentialInvoiceNumber(inv);
              if (exactNum != null && exactNum > maxNum) {
                maxNum = exactNum;
              }
            }
          }
        }
      } catch (e) {
        print('Online getPurchases next num warning: $e');
      }
    }

    // 3. Учитываем только НЕсинхронизированные офлайн-накладные этого магазина И этого аккаунта
    try {
      final storage = LocalStorageService();
      final localDocs = await storage.getLocalInvoices(
        storeId: targetStoreId,
        accountUsername: activeUser.isNotEmpty ? activeUser : null,
      );
      for (var doc in localDocs) {
        if (excludeDocId != null && doc.id == excludeDocId) continue;
        // Если сервер ответил, синхронизированные локальные записи уже учтены выше
        if (gotServerData && doc.isSynchronized) continue;
        if (doc.status == DocumentStatus.draft && !doc.isSynchronized && gotServerData) continue;
        final n = extractStrictSequentialInvoiceNumber(doc.invoiceNumber);
        if (n != null && n > maxNum) {
          maxNum = n;
        }
      }
    } catch (_) {}

    final nextSeq = maxNum > 0 ? (maxNum + 1) : 1;
    return nextSeq.toString();
  }

  List<InvoiceItem> _parseServerPurchaseItems(List<dynamic> rawItems, int pId, {List<InvoiceItem>? previousItems}) {
    final List<InvoiceItem> parsed = [];
    for (final rawItem in rawItems) {
      if (rawItem is! Map) continue;
      final rawQty = rawItem['quantity'] ?? rawItem['batch_qty'] ?? rawItem['qty'] ?? 1.0;
      final qty = (rawQty is num) ? rawQty.toDouble() : double.tryParse(rawQty.toString()) ?? 1.0;
      final rawBuy = rawItem['buy_price'] ?? rawItem['price'] ?? rawItem['cost_price'] ?? 0.0;
      final buy = (rawBuy is num) ? rawBuy.toDouble() : double.tryParse(rawBuy.toString()) ?? 0.0;
      final rawDisc = rawItem['discount'] ?? 0.0;
      final disc = (rawDisc is num) ? rawDisc.toDouble() : double.tryParse(rawDisc.toString()) ?? 0.0;
      final rawTotal = rawItem['total_price'] ?? rawItem['total'];
      final parsedTotal = rawTotal != null
          ? ((rawTotal is num) ? rawTotal.toDouble() : double.tryParse(rawTotal.toString()) ?? 0.0)
          : ((qty * buy - disc) > 0 ? (qty * buy - disc) : 0.0);
      final rawRetail = rawItem['retail_price'] ?? rawItem['sell_price'] ?? rawItem['sale_price'];
      final retail = rawRetail != null
          ? ((rawRetail is num) ? rawRetail.toDouble() : double.tryParse(rawRetail.toString()))
          : null;
      final prodId = rawItem['product_id'] is int
          ? rawItem['product_id'] as int
          : int.tryParse(rawItem['product_id']?.toString() ?? '');
      final rawName = (rawItem['product_name'] ?? rawItem['name'] ?? 'Товар').toString();
      final rawBarcode = (rawItem['barcode'] ?? rawItem['code'] ?? '').toString().trim();

      InvoiceItem? prev;
      if (previousItems != null && prodId != null) {
        for (final cand in previousItems) {
          if (cand.matchedProductId == prodId) {
            prev = cand;
            break;
          }
        }
      }

      parsed.add(InvoiceItem(
        id: (rawItem['id'] ?? rawItem['item_id'] ?? '${pId}_${parsed.length}').toString(),
        rawName: rawName,
        quantity: qty,
        verifiedQuantity: qty,
        buyPrice: buy,
        discount: double.parse((disc > 0 ? disc : 0.0).toStringAsFixed(2)),
        totalPrice: double.parse(parsedTotal.toStringAsFixed(2)),
        unit: (rawItem['unit'] ?? prev?.unit ?? 'шт').toString(),
        barcode: rawBarcode.isNotEmpty ? rawBarcode : prev?.barcode,
        matchedProductId: prodId,
        matchedProductName: rawName,
        matchedBarcode: rawBarcode.isNotEmpty ? rawBarcode : prev?.matchedBarcode,
        currentRetailPrice: (retail != null && retail > 0) ? retail : prev?.currentRetailPrice,
        lastBuyPrice: prev?.lastBuyPrice,
        matchConfidence: 1.0,
        status: ItemStatus.verified,
        isPieceBreakdown: prev?.isPieceBreakdown ?? false,
        unitsPerPackage: prev?.unitsPerPackage,
        packageQuantity: prev?.packageQuantity,
        packageBuyPrice: prev?.packageBuyPrice,
        pieceBarcode: prev?.pieceBarcode,
      ));
    }
    return parsed;
  }

  bool _serverItemsDifferFromLocal(List<InvoiceItem> local, List<InvoiceItem> server) {
    if (local.length != server.length) return true;
    for (int i = 0; i < server.length; i++) {
      final a = local[i];
      final b = server[i];
      if (a.matchedProductId != b.matchedProductId) return true;
      if ((a.quantity - b.quantity).abs() > 0.001) return true;
      if ((a.buyPrice - b.buyPrice).abs() > 0.01) return true;
      if ((a.discount - b.discount).abs() > 0.01) return true;
      if ((a.totalPrice - b.totalPrice).abs() > 0.01) return true;
    }
    return false;
  }

  // Получение актуальной версии одной накладной с сервера gusar.tj (включая скидки и правки сайта)
  Future<InvoiceDocument?> fetchPurchaseById(
    int serverPurchaseId, {
    InvoiceDocument? existingLocal,
  }) async {
    if (serverPurchaseId <= 0) return null;
    if (authToken == null || authToken!.isEmpty || authToken!.startsWith('session_')) {
      await _trySilentReLogin();
    }
    final targetStoreId = jwtLockedStoreId ?? existingLocal?.storeId ?? currentStoreId;

    try {
      Response? resp;
      try {
        resp = await _dio.get('/api/purchases/$serverPurchaseId').timeout(const Duration(seconds: 10));
      } on DioException catch (dioErr) {
        if (dioErr.response?.statusCode == 401 && await _trySilentReLogin()) {
          resp = await _dio.get('/api/purchases/$serverPurchaseId').timeout(const Duration(seconds: 10));
        } else {
          rethrow;
        }
      }

      if (resp.statusCode != 200 || resp.data is! Map) return null;
      final p = Map<String, dynamic>.from(resp.data as Map);
      final pStoreId = p['store_id'] is int ? p['store_id'] as int : int.tryParse(p['store_id']?.toString() ?? '');
      if (targetStoreId > 0 && pStoreId != null && pStoreId != targetStoreId) {
        return null;
      }

      final int effectiveStoreId = pStoreId ?? (targetStoreId > 0 ? targetStoreId : 3);
      final pStatus = (p['status'] ?? 'completed').toString().trim().toLowerCase();
      if (pStatus == 'deleted' || pStatus == 'cancelled') return null;
      final bool isPending = pStatus == 'pending' || pStatus == 'draft';

      final supId = p['supplier_id'] is int ? p['supplier_id'] as int : int.tryParse(p['supplier_id']?.toString() ?? '');
      final supName = (p['supplier_name'] ?? '').toString().trim();
      final invNum = (p['invoice_number'] ?? p['invoice_no'] ?? '$serverPurchaseId').toString().trim();
      final incNum = (p['incoming_invoice_number'] ?? p['incoming_number'] ?? existingLocal?.incomingNumber ?? '').toString().trim();
      final rawTotal = p['total_amount'] ?? 0.0;
      final total = (rawTotal is num) ? rawTotal.toDouble() : double.tryParse(rawTotal.toString()) ?? 0.0;
      final rawDisc = p['discount_amount'] ?? 0.0;
      final discAmt = (rawDisc is num) ? rawDisc.toDouble() : double.tryParse(rawDisc.toString()) ?? 0.0;
      final rawPaid = p['paid_amount'] ?? 0.0;
      final paid = (rawPaid is num) ? rawPaid.toDouble() : double.tryParse(rawPaid.toString()) ?? 0.0;
      final dateStr = (p['purchase_date'] ?? p['created_at'] ?? '').toString();
      final parsedDate = DateTime.tryParse(dateStr) ?? existingLocal?.invoiceDate ?? DateTime.now();

      final List<InvoiceItem> serverItems = (p['items'] is List)
          ? _parseServerPurchaseItems(p['items'] as List, serverPurchaseId, previousItems: existingLocal?.items)
          : (existingLocal?.items ?? []);

      final updatedDoc = InvoiceDocument(
        id: existingLocal?.id ?? 'srv_${effectiveStoreId}_$serverPurchaseId',
        storeId: effectiveStoreId,
        accountUsername: existingLocal?.accountUsername,
        supplierId: supId,
        supplierName: supName.isNotEmpty ? supName : (existingLocal?.supplierName ?? 'Поставщик'),
        invoiceNumber: invNum.isNotEmpty ? invNum : (existingLocal?.invoiceNumber ?? '$serverPurchaseId'),
        incomingNumber: incNum,
        invoiceDate: parsedDate,
        totalAmount: double.parse(total.toStringAsFixed(2)),
        discountAmount: double.parse((discAmt > 0 ? discAmt : 0.0).toStringAsFixed(2)),
        paidAmount: double.parse(paid.toStringAsFixed(2)),
        paymentSource: existingLocal?.paymentSource ?? 'cash_drawer',
        items: serverItems.isNotEmpty ? serverItems : (existingLocal?.items ?? []),
        pagePhotos: existingLocal?.pagePhotos ?? [],
        driverSignaturePath: existingLocal?.driverSignaturePath,
        discrepancyPhotos: existingLocal?.discrepancyPhotos ?? [],
        status: isPending ? DocumentStatus.draft : DocumentStatus.synced,
        isSynchronized: !isPending,
        hasUnsavedChanges: false,
        serverPurchaseId: serverPurchaseId,
        createdAt: existingLocal?.createdAt ?? parsedDate,
      );

      await LocalStorageService().saveInvoice(updatedDoc);
      return updatedDoc;
    } catch (e) {
      print('fetchPurchaseById($serverPurchaseId) warning: $e');
      return null;
    }
  }

  // 6.2 Синхронизация накладных и их статусов для активного магазина (включая вход с другого аккаунта)
  Future<void> syncStoreInvoices({int? storeId, bool fastOnly = false}) async {
    final targetStoreId = (storeId != null && storeId > 0) ? storeId : currentStoreId;
    if (targetStoreId <= 0) return;

    final storage = LocalStorageService();
    String norm(String s) => s.toLowerCase().replaceAll(RegExp(r'["«»„“\s\-\.\,\(\)]+'), '');

    // Если fastOnly == true (быстрое обновление накладных при свайпе вниз или переключении аккаунта),
    // пропускаем тяжелую загрузку полного каталога номенклатуры (9500+ товаров), обновляя сразу накладные!
    if (!fastOnly) {
      try {
        await Future.wait([
          getSuppliers(forceRefresh: true).catchError((_) => <Supplier>[]),
          getProducts(forceRefresh: false).catchError((_) => <Product>[]),
        ]);
        if (_cachedProducts.isNotEmpty) {
          await storage.cacheProducts(_cachedProducts);
        }
      } catch (_) {}
    }

    List<InvoiceDocument> allLocalDocs = await storage.getLocalInvoices();

    // 1. Обновляем привязку товаров в локальных несинхронизированных накладных магазина
    if (_cachedProducts.isNotEmpty) {
      for (final doc in allLocalDocs.where((d) => d.storeId == targetStoreId && !d.isSynchronized)) {
        bool docChanged = false;
        for (final item in doc.items) {
          if (item.matchedProductId == null) {
            final bc = (item.barcode ?? item.matchedBarcode ?? '').trim();
            Product? matchedProd;
            if (bc.isNotEmpty) {
              for (final p in _cachedProducts) {
                if (p.barcode != null && p.barcode!.trim() == bc) {
                  matchedProd = p;
                  break;
                }
              }
            }
            if (matchedProd == null && item.rawName.trim().isNotEmpty) {
              final rawNorm = norm(item.rawName);
              for (final p in _cachedProducts) {
                if (norm(p.name) == rawNorm) {
                  matchedProd = p;
                  break;
                }
              }
            }
            if (matchedProd != null) {
              item.matchedProductId = matchedProd.id;
              item.matchedProductName = matchedProd.name;
              item.matchedBarcode = matchedProd.barcode;
              item.currentRetailPrice = matchedProd.price;
              item.lastBuyPrice = matchedProd.costPrice > 0 ? matchedProd.costPrice : null;
              item.matchConfidence = 1.0;
              item.status = ItemStatus.matched;
              docChanged = true;
            }
          }
        }
        if (docChanged) {
          await storage.saveInvoice(doc);
        }
      }
    }

    // 2. Запрашиваем список проведённых накладных магазина с сервера gusar.tj
    if (authToken == null || authToken!.isEmpty || authToken!.startsWith('session_')) {
      await _trySilentReLogin();
    }
    List<Map<String, dynamic>> serverPurchases = [];
    try {
      Response? response;
      try {
        response = await _dio.get(
          '/api/purchases',
          queryParameters: {'store_id': targetStoreId, 'limit': 200},
        ).timeout(const Duration(seconds: 15));
      } on DioException catch (dioErr) {
        if (dioErr.response?.statusCode == 401) {
          final ok = await _trySilentReLogin();
          if (ok) {
            response = await _dio.get(
              '/api/purchases',
              queryParameters: {'store_id': targetStoreId, 'limit': 200},
            ).timeout(const Duration(seconds: 15));
          }
        }
      }

      if (response != null && response.statusCode == 200 && response.data != null) {
        dynamic raw = response.data;
        List<dynamic> list = [];
        if (raw is List) {
          list = raw;
        } else if (raw is Map && raw['purchases'] is List) {
          list = raw['purchases'];
        } else if (raw is Map && raw['data'] is List) {
          list = raw['data'];
        }
        final allMapped = list
            .where((e) => e is Map)
            .map((e) => Map<String, dynamic>.from(e as Map))
            .toList();
        serverPurchases = allMapped
            .where((p) {
              if (p['store_id'] == null) return false;
              final statusStr = (p['status'] ?? '').toString().trim().toLowerCase();
              if (statusStr == 'deleted' || statusStr == 'cancelled') return false;
              final pStoreId = int.tryParse(p['store_id'].toString());
              return pStoreId != null && pStoreId == targetStoreId;
            })
            .toList();
      }
    } catch (e) {
      print('syncStoreInvoices fetch purchases warning: $e');
    }

    // 3. Сопоставляем серверные накладные с локальными, обновляем их статусы и догружаем накладные магазина
    final Set<String> matchedLocalDocIds = {};
    final List<Map<String, dynamic>> newServerPurchasesToImport = [];

    for (final p in serverPurchases) {
      final pId = p['id'] is int ? p['id'] as int : int.tryParse(p['id']?.toString() ?? '');
      final pStatus = (p['status'] ?? 'completed').toString().trim().toLowerCase();
      final bool isServerPending = pStatus == 'pending' || pStatus == 'draft';
      final rawInvNum = (p['invoice_number'] ?? p['invoice_no'] ?? p['number'] ?? '').toString().trim();
      final rawIncNum = (p['incoming_invoice_number'] ?? p['incoming_number'] ?? '').toString().trim();
      final notes = (p['notes'] ?? '').toString();

      String? notesInvNum;
      String? notesIncNum;
      String? notesSupName;
      if (notes.isNotEmpty) {
        final mInv = RegExp(r'Накладная\s*№\s*([^\s\(]+)').firstMatch(notes);
        if (mInv != null) notesInvNum = mInv.group(1)?.trim();
        final mInc = RegExp(r'\(Вх\.\s*№:\s*([^\)]+)\)').firstMatch(notes);
        if (mInc != null) notesIncNum = mInc.group(1)?.trim();
        final mSup = RegExp(r'\(Поставщик:\s*([^\)]+)\)').firstMatch(notes);
        if (mSup != null) notesSupName = mSup.group(1)?.trim();
      }

      final effectiveInvNum = rawInvNum.isNotEmpty
          ? rawInvNum
          : (notesInvNum != null && notesInvNum.isNotEmpty
              ? notesInvNum
              : (pId != null ? pId.toString() : 'б/н'));
      final effectiveIncNum = rawIncNum.isNotEmpty
          ? rawIncNum
          : (notesIncNum != null && notesIncNum != 'б/н' ? notesIncNum : '');

      final supId = p['supplier_id'] is int ? p['supplier_id'] as int : int.tryParse(p['supplier_id']?.toString() ?? '');
      String supName = (p['supplier_name'] ?? (p['supplier'] is Map ? p['supplier']['name'] : null) ?? notesSupName ?? '').toString().trim();
      if (supName.isEmpty && supId != null) {
        final foundSup = _cachedSuppliers.where((s) => s.id == supId);
        if (foundSup.isNotEmpty) supName = foundSup.first.name;
      }
      if (supName.isEmpty) supName = 'Поставщик';
      final pSupNorm = norm(supName);

      final rawTotal = p['total_amount'] ?? p['total'] ?? p['amount'] ?? 0.0;
      final double pTotal = (rawTotal is num) ? rawTotal.toDouble() : double.tryParse(rawTotal.toString()) ?? 0.0;

      final rawDisc = p['discount_amount'] ?? 0.0;
      final double pDiscount = (rawDisc is num) ? rawDisc.toDouble() : double.tryParse(rawDisc.toString()) ?? 0.0;

      final rawPaid = p['paid_amount'] ?? p['amount_paid'] ?? 0.0;
      final double pPaid = (rawPaid is num) ? rawPaid.toDouble() : double.tryParse(rawPaid.toString()) ?? 0.0;

      final dateStr = (p['purchase_date'] ?? p['date'] ?? p['created_at'])?.toString() ?? '';
      final DateTime pDate = DateTime.tryParse(dateStr) ?? DateTime.now();

      InvoiceDocument? matchedLocal;

      // А) Точное совпадение по серверному ID документа
      for (final doc in allLocalDocs) {
        if (pId != null &&
            (doc.serverPurchaseId == pId ||
                doc.id == 'srv_${targetStoreId}_$pId' ||
                doc.id == 'srv_$pId' ||
                doc.id == pId.toString())) {
          matchedLocal = doc;
          break;
        }
      }

      // Б) Совпадение среди локальных накладных по номеру / входящему номеру / (поставщик + сумма)
      if (matchedLocal == null) {
        for (final doc in allLocalDocs) {
          if (matchedLocalDocIds.contains(doc.id)) continue;
          if (doc.id.startsWith('srv_')) continue;

          final docTotal = doc.totalAmount > 0 ? doc.totalAmount : doc.calculatedTotal;
          final docSupNorm = norm(doc.supplierName);
          final sameSupplier = (supId != null && doc.supplierId == supId) ||
              (pSupNorm.isNotEmpty && docSupNorm.isNotEmpty && (pSupNorm == docSupNorm || pSupNorm.contains(docSupNorm) || docSupNorm.contains(pSupNorm)));
          final sameAmount = pTotal > 0 && docTotal > 0 && (pTotal - docTotal).abs() < 1.0;

          final docInv = doc.invoiceNumber.trim().toLowerCase();
          final docInc = doc.incomingNumber.trim().toLowerCase();

          // 1. По входящему номеру
          if (effectiveIncNum.isNotEmpty && effectiveIncNum != 'б/н') {
            final cleanInc = effectiveIncNum.toLowerCase();
            if ((docInc.isNotEmpty && docInc == cleanInc) || (docInv.isNotEmpty && docInv == cleanInc)) {
              if (doc.storeId == targetStoreId || sameSupplier || sameAmount) {
                matchedLocal = doc;
                break;
              }
            }
          }

          // 2. По системному номеру + совпадение поставщика или суммы
          if (effectiveInvNum.isNotEmpty && effectiveInvNum != 'б/н' && docInv == effectiveInvNum.toLowerCase()) {
            if (doc.storeId == targetStoreId && (sameSupplier || sameAmount)) {
              matchedLocal = doc;
              break;
            }
          }

          // 3. По поставщику + точной сумме накладной (так как сервер хранит supplier_id и total_amount)
          if (sameSupplier && sameAmount && doc.storeId == targetStoreId) {
            matchedLocal = doc;
            break;
          }
        }
      }

      if (matchedLocal != null) {
        matchedLocalDocIds.add(matchedLocal.id);

        // Если в телефоне есть неподтверждённые локальные правки (например, скидка дана в офлайне),
        // сначала пытаемся отправить их на сервер, чтобы не затереть работу пользователя.
        if (matchedLocal.hasUnsavedChanges) {
          bool pushed = false;
          try {
            if (matchedLocal.isSynchronized || matchedLocal.status == DocumentStatus.approved) {
              pushed = await submitPurchase(matchedLocal);
            } else {
              final srvId = await syncPendingDraft(matchedLocal);
              pushed = srvId != null && srvId > 0 && !matchedLocal.hasUnsavedChanges;
            }
          } catch (_) {}
          if (!pushed) {
            continue;
          }
        }

        bool needsSave = false;

        if (pId != null && matchedLocal.serverPurchaseId != pId) {
          matchedLocal.serverPurchaseId = pId;
          needsSave = true;
        }
        final nextStatus = isServerPending ? DocumentStatus.draft : DocumentStatus.synced;
        final nextSynced = !isServerPending;
        if (matchedLocal.isSynchronized != nextSynced || matchedLocal.status != nextStatus) {
          matchedLocal.isSynchronized = nextSynced;
          matchedLocal.status = nextStatus;
          needsSave = true;
        }
        if (matchedLocal.storeId != targetStoreId) {
          matchedLocal.storeId = targetStoreId;
          needsSave = true;
        }
        if (supId != matchedLocal.supplierId && (supId != null || matchedLocal.isSynchronized)) {
          matchedLocal.supplierId = supId;
          needsSave = true;
        }
        if (supName.isNotEmpty && supName != 'Поставщик' && matchedLocal.supplierName != supName) {
          matchedLocal.supplierName = supName;
          needsSave = true;
        }
        if (effectiveInvNum.isNotEmpty && effectiveInvNum != 'б/н' && matchedLocal.invoiceNumber != effectiveInvNum) {
          matchedLocal.invoiceNumber = effectiveInvNum;
          needsSave = true;
        }
        if ((matchedLocal.paidAmount - pPaid).abs() > 0.01) {
          matchedLocal.paidAmount = double.parse(pPaid.toStringAsFixed(2));
          needsSave = true;
        }
        if ((matchedLocal.discountAmount - pDiscount).abs() > 0.01) {
          matchedLocal.discountAmount = double.parse((pDiscount > 0 ? pDiscount : 0.0).toStringAsFixed(2));
          needsSave = true;
        }
        if ((matchedLocal.totalAmount - pTotal).abs() > 0.01 && (pTotal > 0 || matchedLocal.isSynchronized)) {
          matchedLocal.totalAmount = double.parse(pTotal.toStringAsFixed(2));
          needsSave = true;
        }
        if (pId != null && p['items'] is List && (p['items'] as List).isNotEmpty) {
          final serverItems = _parseServerPurchaseItems(
            p['items'] as List,
            pId,
            previousItems: matchedLocal.items,
          );
          if (serverItems.isNotEmpty && _serverItemsDifferFromLocal(matchedLocal.items, serverItems)) {
            matchedLocal.items = serverItems;
            needsSave = true;
          }
        }

        if (needsSave) {
          matchedLocal.hasUnsavedChanges = false;
          await storage.saveInvoice(matchedLocal);
        }
      } else if (pId != null && pId > 0) {
        newServerPurchasesToImport.add({
          'raw': p,
          'pId': pId,
          'invNum': effectiveInvNum,
          'incNum': effectiveIncNum,
          'supId': supId,
          'supName': supName,
          'total': pTotal,
          'discount': pDiscount,
          'paid': pPaid,
          'date': pDate,
          'isPending': isServerPending,
        });
      }
    }

    // 4. Авто-отправка и фоновый бэкап локальных накладных магазина при восстановлении сети
    for (final doc in allLocalDocs.where((d) => d.storeId == targetStoreId && !d.isSynchronized && !matchedLocalDocIds.contains(d.id))) {
      if (doc.status == DocumentStatus.approved && doc.unmatchedCount == 0 && doc.items.isNotEmpty) {
        try {
          final submitted = await submitPurchase(doc);
          if (submitted) {
            doc.isSynchronized = true;
            doc.status = DocumentStatus.synced;
            await storage.saveInvoice(doc);
          }
        } catch (_) {}
      } else if (doc.status != DocumentStatus.synced) {
        try {
          await syncPendingDraft(doc);
        } catch (_) {}
      }
    }

    // 5. Импортируем накладные этого магазина с сервера (для отображения при входе с другого аккаунта)
    if (newServerPurchasesToImport.isNotEmpty) {
      final toImport = newServerPurchasesToImport.take(50).toList();
      int breakdownFetchedCount = 0;

      for (final entry in toImport) {
        final Map<String, dynamic> p = entry['raw'] as Map<String, dynamic>;
        final int pId = entry['pId'] as int;
        final String invNum = entry['invNum'] as String;
        final String incNum = entry['incNum'] as String;
        final int? supId = entry['supId'] as int?;
        final String supName = entry['supName'] as String;
        final double total = entry['total'] as double;
        final double discount = (entry['discount'] as num?)?.toDouble() ?? 0.0;
        final double paid = entry['paid'] as double;
        final DateTime date = entry['date'] as DateTime;
        final bool isPending = entry['isPending'] == true;

        final List<InvoiceItem> itemsList = [];
        if (p['items'] is List && (p['items'] as List).isNotEmpty) {
          itemsList.addAll(_parseServerPurchaseItems(p['items'] as List, pId));
        } else if (breakdownFetchedCount < (fastOnly ? 3 : 10)) {
          breakdownFetchedCount++;
          try {
            final bdResp = await _dio.get('/api/purchases/$pId/sales-breakdown').timeout(const Duration(seconds: 3));
            if (bdResp.statusCode == 200 && bdResp.data is Map && bdResp.data['items'] is List) {
              for (final rawItem in (bdResp.data['items'] as List)) {
                if (rawItem is Map) {
                  final rawQty = rawItem['batch_qty'] ?? rawItem['quantity'] ?? rawItem['qty'] ?? 1.0;
                  final qty = (rawQty is num) ? rawQty.toDouble() : double.tryParse(rawQty.toString()) ?? 1.0;
                  final rawBuy = rawItem['buy_price'] ?? rawItem['price'] ?? 0.0;
                  final buy = (rawBuy is num) ? rawBuy.toDouble() : double.tryParse(rawBuy.toString()) ?? 0.0;
                  final prodId = rawItem['product_id'] is int ? rawItem['product_id'] as int : int.tryParse(rawItem['product_id']?.toString() ?? '');
                  final rawName = (rawItem['product_name'] ?? rawItem['name'] ?? 'Товар').toString();

                  itemsList.add(InvoiceItem(
                    id: (rawItem['item_id'] ?? rawItem['id'] ?? '${pId}_${itemsList.length}').toString(),
                    rawName: rawName,
                    quantity: qty,
                    verifiedQuantity: qty,
                    buyPrice: buy,
                    totalPrice: qty * buy,
                    unit: 'шт',
                    matchedProductId: prodId,
                    matchedProductName: rawName,
                    matchConfidence: 1.0,
                    status: ItemStatus.verified,
                  ));
                }
              }
            }
          } catch (_) {}
        }

        final List<String> photos = [];
        if (p['receipt_url'] != null && p['receipt_url'].toString().isNotEmpty) {
          photos.add(p['receipt_url'].toString());
        }
        if (p['photo_url'] != null && p['photo_url'].toString().isNotEmpty) {
          photos.add(p['photo_url'].toString());
        }

        final newDoc = InvoiceDocument(
          id: 'srv_${targetStoreId}_$pId',
          storeId: targetStoreId,
          supplierId: supId,
          supplierName: supName,
          invoiceNumber: invNum,
          incomingNumber: incNum,
          invoiceDate: date,
          totalAmount: total,
          discountAmount: discount,
          paidAmount: paid,
          items: itemsList,
          pagePhotos: photos,
          status: isPending ? DocumentStatus.draft : DocumentStatus.synced,
          isSynchronized: !isPending,
          hasUnsavedChanges: false,
          serverPurchaseId: pId,
          createdAt: date,
        );
        await storage.saveInvoice(newDoc);
      }
    }
  }

  // Синхронизация централизованного словаря синонимов поставщиков с сервером gusar.tj
  Future<List<Map<String, dynamic>>> fetchSupplierAliases({int? storeId}) async {
    final targetStoreId = jwtLockedStoreId ?? storeId ?? currentStoreId;
    if (targetStoreId <= 0) return [];
    try {
      final resp = await _dio.get(
        '/api/supplier-aliases',
        queryParameters: {'store_id': targetStoreId},
      ).timeout(const Duration(seconds: 8));
      if (resp.statusCode == 200 && resp.data is Map && resp.data['aliases'] is List) {
        return (resp.data['aliases'] as List)
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
      }
    } catch (e) {
      print('fetchSupplierAliases warning: $e');
    }
    return [];
  }

  Future<AliasSyncResult> saveSupplierAliasOnServer({
    required String supplierName,
    required String rawName,
    required int productId,
    int? supplierId,
    int? storeId,
    double? buyPrice,
    bool replaceForRawName = false,
  }) async {
    lastSaveAliasError = null;
    final targetStoreId = jwtLockedStoreId ?? storeId ?? currentStoreId;
    if (targetStoreId <= 0 || productId <= 0 || productId >= 100000000) {
      return const AliasSyncResult(AliasSyncStatus.rejected, error: 'Некорректный ID магазина или товара');
    }
    try {
      final resp = await _dio.post(
        '/api/supplier-aliases',
        data: {
          'store_id': targetStoreId,
          'supplier_name': supplierName.trim(),
          'raw_name': rawName.trim(),
          'product_id': productId,
          if (supplierId != null && supplierId > 0 && supplierId < 1000000) 'supplier_id': supplierId,
          if (buyPrice != null && buyPrice > 0) 'buy_price': buyPrice,
          if (replaceForRawName) 'replace_for_raw_name': true,
        },
      ).timeout(const Duration(seconds: 10));
      if (resp.statusCode == 200 || resp.statusCode == 201) {
        return const AliasSyncResult(AliasSyncStatus.synced);
      }
      final err = 'HTTP ${resp.statusCode}';
      lastSaveAliasError = err;
      return AliasSyncResult(AliasSyncStatus.retryLater, error: err);
    } on DioException catch (dioErr) {
      final code = dioErr.response?.statusCode;
      final respData = dioErr.response?.data;
      final serverMsg = (respData is Map)
          ? (respData['error'] ?? respData['message'])?.toString()
          : null;
      final msg = serverMsg ?? (code != null ? 'HTTP $code' : (dioErr.message ?? 'Ошибка сети'));
      lastSaveAliasError = msg;
      print('saveSupplierAliasOnServer warning ($code): $msg');
      if (code != null && code >= 400 && code < 500 && code != 401 && code != 408 && code != 429) {
        return AliasSyncResult(AliasSyncStatus.rejected, error: msg);
      }
      return AliasSyncResult(AliasSyncStatus.retryLater, error: msg);
    } catch (e) {
      final msg = e.toString();
      lastSaveAliasError = msg;
      print('saveSupplierAliasOnServer warning: $msg');
      return AliasSyncResult(AliasSyncStatus.retryLater, error: msg);
    }
  }

  Future<AliasSyncResult> deleteSupplierAliasOnServer({
    required String supplierName,
    required String rawName,
    int? productId,
    int? storeId,
  }) async {
    final targetStoreId = jwtLockedStoreId ?? storeId ?? currentStoreId;
    if (targetStoreId <= 0 || rawName.trim().isEmpty) {
      return const AliasSyncResult(AliasSyncStatus.rejected, error: 'Некорректные данные для удаления');
    }
    try {
      final resp = await _dio.delete(
        '/api/supplier-aliases',
        data: {
          'store_id': targetStoreId,
          'supplier_name': supplierName.trim(),
          'raw_name': rawName.trim(),
          if (productId != null && productId > 0 && productId < 100000000) 'product_id': productId,
        },
      ).timeout(const Duration(seconds: 10));
      if (resp.statusCode == 200 || resp.statusCode == 204) {
        return const AliasSyncResult(AliasSyncStatus.synced);
      }
      return AliasSyncResult(AliasSyncStatus.retryLater, error: 'HTTP ${resp.statusCode}');
    } on DioException catch (dioErr) {
      final code = dioErr.response?.statusCode;
      final msg = dioErr.message ?? 'HTTP $code';
      print('deleteSupplierAliasOnServer warning ($code): $msg');
      if (code != null && code >= 400 && code < 500 && code != 401 && code != 408 && code != 429) {
        return AliasSyncResult(AliasSyncStatus.rejected, error: msg);
      }
      return AliasSyncResult(AliasSyncStatus.retryLater, error: msg);
    } catch (e) {
      print('deleteSupplierAliasOnServer warning: $e');
      return AliasSyncResult(AliasSyncStatus.retryLater, error: e.toString());
    }
  }

  // Мгновенная фоновая синхронизация черновика накладной в статус 'pending' (⏳ В ожидании) на сервере gusar.tj
  Future<int?> syncPendingDraft(InvoiceDocument document) async {
    if (document.isSynchronized || document.status == DocumentStatus.synced) {
      return document.serverPurchaseId;
    }
    if (authToken == null || authToken!.isEmpty || authToken!.startsWith('session_')) {
      final relogOk = await _trySilentReLogin();
      if (!relogOk) return null;
    }

    final int targetStoreId = jwtLockedStoreId ?? (document.storeId > 0 ? document.storeId : currentStoreId);
    if (targetStoreId <= 0) return null;

    try {
      String cleanInvNum = document.invoiceNumber.trim();
      if (cleanInvNum.isEmpty || cleanInvNum == 'б/н') {
        cleanInvNum = await fetchNextSequentialInvoiceNumber(storeId: targetStoreId);
        document.invoiceNumber = cleanInvNum;
      }

      final int? verifiedSupplierId =
          (document.supplierId != null && document.supplierId! > 0 && document.supplierId! < 1000000)
              ? document.supplierId
              : null;

      final List<Map<String, dynamic>> itemsPayload = buildPendingPurchaseItemsPayload(document.items);
      final double discountAmt = document.effectiveDiscountAmount;
      final double total = document.totalAmount > 0
          ? document.totalAmount
          : ((document.grossSubtotal - discountAmt) > 0 ? (document.grossSubtotal - discountAmt) : 0.0);
      final double paid = document.paidAmount > 0 ? document.paidAmount : 0.0;
      final String effectivePaymentSource = paid > 0
          ? (document.paymentSource.trim().isNotEmpty ? document.paymentSource.trim() : 'cash_drawer')
          : 'cash_drawer';
      final cleanIncoming = document.incomingNumber.trim().isNotEmpty ? document.incomingNumber.trim() : 'б/н';
      final paperDateStr = document.invoiceDate.toIso8601String().substring(0, 10);

      Map<String, dynamic> buildPayload(String invNum) => {
            'store_id': targetStoreId,
            'supplier_id': verifiedSupplierId,
            'invoice_number': invNum,
            'invoice_no': invNum,
            'incoming_invoice_number': cleanIncoming,
            'incoming_number': cleanIncoming,
            'incoming_date': paperDateStr,
            'status': 'pending',
            'date': DateTime.now().toIso8601String(),
            'total_amount': double.parse(total.toStringAsFixed(2)),
            'discount_amount': double.parse(discountAmt.toStringAsFixed(2)),
            'paid_amount': double.parse(paid.toStringAsFixed(2)),
            'payment_source': effectivePaymentSource,
            'source': effectivePaymentSource,
            'idempotencyKey': 'gscan_pending_${targetStoreId}_${document.id}',
            'items': itemsPayload,
          };

      if (document.serverPurchaseId != null && document.serverPurchaseId! > 0) {
        try {
          final resp = await _dio
              .put('/api/purchases/${document.serverPurchaseId}', data: buildPayload(cleanInvNum))
              .timeout(const Duration(seconds: 10));
          if (resp.statusCode == 200 || resp.statusCode == 201) {
            document.hasUnsavedChanges = false;
            await LocalStorageService().saveInvoice(document);
            return document.serverPurchaseId;
          }
        } on DioException catch (dioErr) {
          final status = dioErr.response?.statusCode;
          final code = dioErr.response?.data is Map ? dioErr.response?.data['code']?.toString() : null;
          if (status == 409 && code == 'ALREADY_COMPLETED') {
            document.isSynchronized = true;
            document.status = DocumentStatus.synced;
            await LocalStorageService().saveInvoice(document);
            return document.serverPurchaseId;
          }
          if (status == 404) {
            document.serverPurchaseId = null;
          } else {
            return document.serverPurchaseId;
          }
        }
      }

      if (document.serverPurchaseId == null) {
        Response? postResp;
        try {
          postResp = await _dio
              .post('/api/purchases', data: buildPayload(cleanInvNum))
              .timeout(const Duration(seconds: 10));
        } on DioException catch (dioErr) {
          final status = dioErr.response?.statusCode;
          final code = dioErr.response?.data is Map ? dioErr.response?.data['code']?.toString() : null;
          if (status == 409 && code == 'DUPLICATE_INVOICE') {
            final freshNum = await fetchNextSequentialInvoiceNumber(storeId: targetStoreId);
            if (freshNum.isNotEmpty && freshNum != cleanInvNum) {
              cleanInvNum = freshNum;
              document.invoiceNumber = freshNum;
              postResp = await _dio
                  .post('/api/purchases', data: buildPayload(cleanInvNum))
                  .timeout(const Duration(seconds: 10));
            }
          } else {
            return null;
          }
        }

        if (postResp != null && (postResp.statusCode == 200 || postResp.statusCode == 201) && postResp.data is Map) {
          final rawId = postResp.data['id'];
          final int? createdId = rawId is int ? rawId : int.tryParse(rawId?.toString() ?? '');
          if (createdId != null && createdId > 0) {
            document.serverPurchaseId = createdId;
          }
          final srvNum = postResp.data['invoice_number']?.toString().trim() ?? '';
          if (srvNum.isNotEmpty) {
            document.invoiceNumber = srvNum;
          }
          document.hasUnsavedChanges = false;
          await LocalStorageService().saveInvoice(document);
          return document.serverPurchaseId;
        }
      }
    } catch (e) {
      print('syncPendingDraft warning: $e');
    }
    return document.serverPurchaseId;
  }

  Future<void> deletePendingDraftOnServer(int serverPurchaseId) async {
    if (serverPurchaseId <= 0) return;
    try {
      await _dio
          .delete('/api/purchases/$serverPurchaseId', queryParameters: {'pendingOnly': 'true'})
          .timeout(const Duration(seconds: 8));
    } catch (e) {
      print('deletePendingDraftOnServer warning: $e');
    }
  }

  // 7. Отправка приходной накладной и прямое зачисление в остатки базы gusar.tj (с idempotencyKey и защитой от бесконечного повтора)
  Future<bool> submitPurchase(InvoiceDocument document, {int retryDepth = 0}) async {
    lastSubmitError = null;
    try {
      final isDebt = document.paidAmount <= 0;
      String rawInvNum = document.invoiceNumber.trim();
      if (rawInvNum.isEmpty || rawInvNum == 'б/н') {
        rawInvNum = await fetchNextSequentialInvoiceNumber();
        document.invoiceNumber = rawInvNum;
      }
      final cleanInvNum = rawInvNum;
      final double discountAmt = document.effectiveDiscountAmount;
      final double total = document.totalAmount > 0
          ? document.totalAmount
          : ((document.grossSubtotal - discountAmt) > 0 ? (document.grossSubtotal - discountAmt) : 0.0);
      final double paid = isDebt ? 0.0 : document.paidAmount;

      // 1. Проверяем и валидируем контрагента:
      int? verifiedSupplierId;
      final rawSupName = document.supplierName.trim();

      // Санитизация: если в документе локальный псевдо-ID (>= 1,000,000 или <= 0), обнуляем
      if (document.supplierId != null && (document.supplierId! <= 0 || document.supplierId! >= 1000000)) {
        document.supplierId = null;
      }

      // Всегда опрашиваем сервер для получения актуального и достоверного списка контрагентов
      List<Supplier> serverSuppliers = [];
      try {
        serverSuppliers = await getSuppliers(forceRefresh: true);
      } catch (_) {
        serverSuppliers = _cachedSuppliers.where((s) => s.id > 0 && s.id < 1000000).toList();
      }

      // Функция нормализации для надёжного сопоставления (без кавычек, скобок, пробелов)
      String norm(String s) => s.toLowerCase().replaceAll(RegExp(r'["«»„“\s\-\.\,\(\)]+'), '');

      // А) Если в документе уже был ID, проверяем его реальное наличие в базе магазина
      if (document.supplierId != null && document.supplierId! > 0 && document.supplierId! < 1000000) {
        final exists = serverSuppliers.any((s) => s.id == document.supplierId);
        if (exists) {
          verifiedSupplierId = document.supplierId;
        }
      }

      // Б) Если ID не подтвержден, ищем по нормализованному названию среди контрагентов базы
      if (verifiedSupplierId == null && rawSupName.isNotEmpty) {
        final targetNorm = norm(rawSupName);
        for (final s in serverSuppliers) {
          if (s.id > 0 && s.id < 1000000) {
            final sNorm = norm(s.name);
            if (sNorm == targetNorm || (targetNorm.length > 3 && (sNorm.contains(targetNorm) || targetNorm.contains(sNorm)))) {
              verifiedSupplierId = s.id;
              document.supplierId = s.id;
              break;
            }
          }
        }

        // В) Если контрагента еще нет в базе gusar.tj, создаем его на сервере прямо сейчас
        if (verifiedSupplierId == null) {
          try {
            final newSup = await createSupplier(rawSupName);
            if (newSup != null && newSup.id > 0 && newSup.id < 1000000) {
              verifiedSupplierId = newSup.id;
              document.supplierId = newSup.id;
            }
          } catch (_) {}
        }
      }

      // 2. Формируем позиции с гарантированной проверкой серверных ID в базе gusar.tj
      final List<Map<String, dynamic>> itemsPayload = [];
      for (var item in document.items) {
        int? productId = item.matchedProductId;
        bool isRealServerId = false;

        // Проверяем: это валидный серверный ID (не мок, не таймстамп)
        if (productId != null && productId > 0 && productId < 100000000 && !(productId >= 101 && productId <= 110)) {
          final inCache = _cachedProducts.any((p) => p.id == productId && p.id < 100000000 && !(p.id >= 101 && p.id <= 110));
          if (inCache) {
            isRealServerId = true;
          }
        }

        // Если ID не подтвержден сервером — ищем реальный товар на сервере gusar.tj
        if (!isRealServerId) {
          final bc = (item.barcode ?? item.matchedBarcode ?? '').trim();
          Product? found;
          if (bc.isNotEmpty) {
            found = await searchProductOnServer(bc);
          }
          if (found == null) {
            final cleanName = item.rawName.trim();
            if (cleanName.isNotEmpty) {
              found = await searchProductOnServer(cleanName);
            }
          }

          if (found != null && found.id > 0 && found.id < 100000000 && !(found.id >= 101 && found.id <= 110)) {
            productId = found.id;
            item.matchedProductId = found.id;
            isRealServerId = true;
          }
        }

        // Если товар отсутствует на сервере gusar.tj — регистрируем его карточку (строго БЕЗ мок-таймстампа!)
        if (!isRealServerId) {
          try {
            final newProd = await createProduct(
              name: item.rawName.trim(),
              barcode: item.barcode ?? item.matchedBarcode ?? '',
              price: item.currentRetailPrice ?? (item.buyPrice > 0 ? (item.buyPrice * 1.25) : 10.0),
              costPrice: item.buyPrice > 0 ? item.buyPrice : 1.0,
              unit: item.unit.isNotEmpty ? item.unit : 'шт',
              allowLocalFallback: false, // Запрещено генерировать локальные таймстампы при сетевом оприходовании
            );
            if (newProd != null && newProd.id > 0 && newProd.id < 100000000 && !(newProd.id >= 101 && newProd.id <= 110)) {
              productId = newProd.id;
              item.matchedProductId = newProd.id;
              isRealServerId = true;
            }
          } catch (createErr) {
            print('Auto-create product on server error: $createErr');
          }
        }

        // Защита от Foreign Key Constraint crash в Prisma:
        // Если ID товара не существует в PostgreSQL на сервере — запрещено отправлять фальшивый ID!
        if (!isRealServerId || productId == null) {
          lastSubmitError = 'Товар "${item.rawName}" не зарегистрирован в базе gusar.tj. '
              'Пожалуйста, создайте товар в каталоге или подключитесь к интернету для синхронизации.';
          return false;
        }

        final rawQty = item.verifiedQuantity > 0 ? item.verifiedQuantity : item.quantity;
        final double cleanQty = double.tryParse(rawQty.toStringAsFixed(3)) ?? rawQty;
        final double cleanBuy = item.buyPrice > 0 ? double.tryParse(item.buyPrice.toStringAsFixed(2)) ?? item.buyPrice : 0.01;
        final double cleanDiscount = item.discount > 0
            ? (double.tryParse(item.discount.clamp(0.0, item.grossTotal).toStringAsFixed(2)) ?? 0.0)
            : 0.0;
        final double? cleanRetail = item.currentRetailPrice != null && item.currentRetailPrice! > 0
            ? double.tryParse(item.currentRetailPrice!.toStringAsFixed(2))
            : null;

        itemsPayload.add({
          'product_id': productId,
          'quantity': cleanQty > 0 ? cleanQty : 1.0,
          'buy_price': cleanBuy,
          'discount': cleanDiscount,
          if (cleanRetail != null) 'retail_price': cleanRetail,
          if (cleanRetail != null) 'sell_price': cleanRetail,
        });
      }

      if (itemsPayload.isEmpty) {
        lastSubmitError = 'Нет привязанных товаров для оприходования.';
        return false;
      }

      final double debtAmount = (total - paid) > 0.001 ? (total - paid) : 0.0;
      final cleanIncoming = document.incomingNumber.trim().isNotEmpty
          ? document.incomingNumber.trim()
          : (document.invoiceNumber.trim() != cleanInvNum ? document.invoiceNumber.trim() : 'б/н');

      final String effectivePaymentSource = paid > 0
          ? (document.paymentSource.trim().isNotEmpty ? document.paymentSource.trim() : 'cash_drawer')
          : 'unpaid';
      final nowIso = DateTime.now().toIso8601String();
      final paperDateStr = document.invoiceDate.toIso8601String().substring(0, 10);
      final purchasePayload = {
        'store_id': jwtLockedStoreId ?? currentStoreId,
        'supplier_id': verifiedSupplierId,
        'invoice_number': cleanInvNum,
        'invoice_no': cleanInvNum,
        'incoming_invoice_number': cleanIncoming,
        'incoming_number': cleanIncoming,
        'incoming_date': paperDateStr,
        // Дата поступления в базу магазина — реальное текущее время, чтобы накладная всегда была сверху!
        'date': nowIso,
        'status': 'completed',
        'total_amount': double.parse(total.toStringAsFixed(2)),
        'discount_amount': double.parse(discountAmt.toStringAsFixed(2)),
        // Сумма оплаты и остаток долга по накладной
        'paid_amount': isDebt ? 0.0 : double.parse(paid.toStringAsFixed(2)),
        'amount_paid': isDebt ? 0.0 : double.parse(paid.toStringAsFixed(2)),
        'debt_amount': double.parse(debtAmount.toStringAsFixed(2)),
        'remaining_amount': double.parse(debtAmount.toStringAsFixed(2)),
        'unpaid_amount': double.parse(debtAmount.toStringAsFixed(2)),
        'payment_status': isDebt ? 'debt' : (debtAmount > 0.001 ? 'partial' : 'paid'),
        'is_debt': (isDebt || debtAmount > 0.001) ? 1 : 0,
        'payment_source': effectivePaymentSource,
        'source': effectivePaymentSource,
        'idempotencyKey': 'gscan_${jwtLockedStoreId ?? currentStoreId}_${document.id}',
        'notes': 'Накладная №$cleanInvNum (Вх. №: $cleanIncoming от $paperDateStr) (Поставщик: ${document.supplierName}) [${isDebt ? "В ДОЛГ: ${debtAmount.toStringAsFixed(2)} TJS" : (debtAmount > 0.001 ? "ОПЛАЧЕНО: ${paid.toStringAsFixed(2)} TJS, ДОЛГ: ${debtAmount.toStringAsFixed(2)} TJS" : "ОПЛАЧЕНО ПОЛНОСТЬЮ: ${paid.toStringAsFixed(2)} TJS")}]',
        'items': itemsPayload,
      };

      Response response;
      if (document.serverPurchaseId != null && document.serverPurchaseId! > 0) {
        try {
          response = await _dio.put('/api/purchases/${document.serverPurchaseId}', data: purchasePayload);
        } on DioException catch (putErr) {
          final st = putErr.response?.statusCode;
          final code = putErr.response?.data is Map ? putErr.response?.data['code']?.toString() : null;
          if (st == 409 && code == 'ALREADY_COMPLETED') {
            return true;
          }
          if (st == 404) {
            document.serverPurchaseId = null;
            response = await _dio.post('/api/purchases', data: purchasePayload);
          } else {
            rethrow;
          }
        }
      } else {
        response = await _dio.post('/api/purchases', data: purchasePayload);
      }

      if (response.statusCode == 200 || response.statusCode == 201) {
        if (response.data is Map && response.data['id'] != null) {
          final rawId = response.data['id'];
          final parsedId = rawId is int ? rawId : int.tryParse(rawId.toString());
          if (parsedId != null && parsedId > 0) {
            document.serverPurchaseId = parsedId;
          }
        }
        document.hasUnsavedChanges = false;
        return true;
      } else {
        lastSubmitError = response.data?['error']?.toString() ?? response.data?['message']?.toString() ?? 'Ошибка сервера ${response.statusCode}';
        return false;
      }
    } on DioException catch (dioErr) {
      if (dioErr.response?.statusCode == 401 && retryDepth < 1) {
        final relogOk = await _trySilentReLogin();
        if (relogOk) {
          return submitPurchase(document, retryDepth: retryDepth + 1);
        }
      }

      if (dioErr.type == DioExceptionType.connectionTimeout ||
          dioErr.type == DioExceptionType.receiveTimeout ||
          dioErr.type == DioExceptionType.sendTimeout) {
        lastSubmitError = 'Превышено время ожидания ответа от сервера gusar.tj (таймаут соединения). Проверьте интернет-соединение на телефоне и повторите отправку.';
      } else if (dioErr.response?.statusCode == 403) {
        lastSubmitError = 'Доступ запрещён (403): у текущего пользователя нет прав на оприходование накладных в магазине №$currentStoreId.';
      } else if (dioErr.response?.statusCode == 500) {
        final rawErr = dioErr.response?.data?.toString() ?? '';
        if (rawErr.contains('Foreign key constraint violated') || rawErr.contains('purchase_items_product_id_fkey')) {
          lastSubmitError = 'Ошибка базы данных gusar.tj: один из товаров накладной отсутствует в каталоге сервера. Пожалуйста, синхронизируйте справочник товаров.';
        } else {
          final serverMsg = dioErr.response?.data?['error'] ?? dioErr.response?.data?['message'];
          lastSubmitError = serverMsg?.toString() ?? 'Внутренняя ошибка сервера gusar.tj (500). Попробуйте через несколько секунд.';
        }
      } else {
        final serverMsg = dioErr.response?.data?['error'] ?? dioErr.response?.data?['message'];
        lastSubmitError = serverMsg?.toString() ?? dioErr.message ?? 'Ошибка сети при отправке накладной';
      }
      print('Submit purchase dio error: $lastSubmitError');
      return false;
    } catch (e) {
      lastSubmitError = e.toString();
      print('Submit purchase error: $e');
      return false;
    }
  }
}
