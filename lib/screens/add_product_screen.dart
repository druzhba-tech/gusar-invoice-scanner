import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import '../models/product.dart';
import '../services/api_service.dart';
import '../services/voice_product_service.dart';
import '../utils/image_utils.dart';
import '../utils/top_notification.dart';
import '../widgets/barcode_scanner_dialog.dart';
import 'square_camera_screen.dart';

class AddProductScreen extends StatefulWidget {
  final String? initialName;
  final double? initialCostPrice;
  final double? initialRetailPrice;
  final double? initialWholesalePrice;
  final String? initialBarcode;
  final ProductType? initialType;

  const AddProductScreen({
    super.key,
    this.initialName,
    this.initialCostPrice,
    this.initialRetailPrice,
    this.initialWholesalePrice,
    this.initialBarcode,
    this.initialType,
  });

  @override
  State<AddProductScreen> createState() => _AddProductScreenState();
}

class _AddProductScreenState extends State<AddProductScreen> {
  final ApiService _api = ApiService();
  final ImagePicker _picker = ImagePicker();
  final _formKey = GlobalKey<FormState>();

  late TextEditingController _nameCtrl;
  late TextEditingController _barcodeCtrl;
  late TextEditingController _pluCtrl;
  late TextEditingController _costPriceCtrl;
  late TextEditingController _retailPriceCtrl;
  late TextEditingController _wholesalePriceCtrl;
  late TextEditingController _categoryCtrl;

  ProductType _selectedType = ProductType.barcode;
  String _selectedUnit = 'шт';
  File? _imageFile;
  int _imageRotationTurns = 0; // 0, 1, 2, 3 (для поворота на 90 градусов)
  bool _isSaving = false;
  final AudioRecorder _audioRecorder = AudioRecorder();
  final VoiceProductService _voiceService = VoiceProductService();
  VoiceParseState _voiceState = const VoiceParseIdle();
  Timer? _voiceTimer;
  String? _activeRecordingPath;

  final List<String> _commonUnits = ['шт', 'кг', 'л', 'уп', 'пач', 'кор', 'бутыл'];

  @override
  void initState() {
    super.initState();
    _selectedType = widget.initialType ?? ProductType.barcode;
    _nameCtrl = TextEditingController(text: widget.initialName ?? '');
    _barcodeCtrl = TextEditingController(text: widget.initialBarcode ?? '');
    _pluCtrl = TextEditingController();
    _costPriceCtrl = TextEditingController(
      text: widget.initialCostPrice != null && widget.initialCostPrice! > 0
          ? widget.initialCostPrice!.toStringAsFixed(2)
          : '',
    );
    _retailPriceCtrl = TextEditingController(
      text: widget.initialRetailPrice != null && widget.initialRetailPrice! > 0
          ? widget.initialRetailPrice!.toStringAsFixed(2)
          : '',
    );
    _wholesalePriceCtrl = TextEditingController(
      text: widget.initialWholesalePrice != null && widget.initialWholesalePrice! > 0
          ? widget.initialWholesalePrice!.toStringAsFixed(2)
          : '',
    );
    _categoryCtrl = TextEditingController(text: 'Общая');

    if (_selectedType == ProductType.weight) {
      _selectedUnit = 'кг';
      _generateNextPlu();
    } else if (_selectedType == ProductType.internal) {
      if (_barcodeCtrl.text.isEmpty) {
        _generateInternalCode();
      }
    }
    _loadStoreData();
  }

  Future<void> _loadStoreData() async {
    if (_api.cachedProducts.isEmpty) {
      await _api.getProducts();
      if (mounted) {
        setState(() {
          if (_selectedType == ProductType.weight) {
            _generateNextPlu();
          } else if (_selectedType == ProductType.internal && _barcodeCtrl.text.isEmpty) {
            _barcodeCtrl.text = _calculateNextInternalCode();
          }
        });
      }
    }
  }

  @override
  void dispose() {
    _voiceTimer?.cancel();
    unawaited(_audioRecorder.dispose());
    _deleteFileSilently(_activeRecordingPath);
    _nameCtrl.dispose();
    _barcodeCtrl.dispose();
    _pluCtrl.dispose();
    _costPriceCtrl.dispose();
    _retailPriceCtrl.dispose();
    _wholesalePriceCtrl.dispose();
    _categoryCtrl.dispose();
    super.dispose();
  }

  // Расчёт процента наценки
  String? get _markupPercentage {
    final cost = double.tryParse(_costPriceCtrl.text.replaceAll(',', '.')) ?? 0;
    final retail = double.tryParse(_retailPriceCtrl.text.replaceAll(',', '.')) ?? 0;
    if (cost <= 0 || retail <= 0) return null;
    final markup = ((retail - cost) / cost) * 100;
    return '${markup >= 0 ? '+' : ''}${markup.toStringAsFixed(1)}%';
  }

  // Сканирование штрихкода через камеру
  Future<void> _scanBarcode() async {
    final scanned = await BarcodeScannerDialog.scan(context);
    if (scanned != null && scanned.isNotEmpty) {
      setState(() {
        _barcodeCtrl.text = scanned;
      });
      _checkDuplicateBarcode(scanned);
    }
  }

  // Проверка на дубликат штрихкода
  void _checkDuplicateBarcode(String barcode) {
    for (var p in _api.cachedProducts) {
      if (p.barcode != null && p.barcode!.trim() == barcode.trim()) {
        TopNotification.showWarning(context, 'Товар с таким штрихкодом уже есть в базе:\n"${p.name}"');
        break;
      }
    }
  }

  // Автоматический расчёт следующего 6-значного внутреннего кода в последовательности
  String _calculateNextInternalCode() {
    int maxCode = 100000;
    final currentStoreId = _api.currentStoreId;
    for (var p in _api.cachedProducts) {
      if (currentStoreId > 0 && p.storeId > 0 && p.storeId != currentStoreId) {
        continue;
      }
      final candidates = <String>[
        if (p.barcode != null && p.barcode!.trim().isNotEmpty)
          ...p.barcode!.split(RegExp(r'[\s,;|]+')),
        if (p.article != null && p.article!.trim().isNotEmpty) p.article!.trim(),
      ];
      for (final rawTok in candidates) {
        final code = rawTok.trim();
        if (RegExp(r'^[1-8]\d{5}$').hasMatch(code)) {
          final val = int.tryParse(code);
          if (val != null && val >= 100000 && val < 999999 && val > maxCode) {
            maxCode = val;
          }
        }
      }
    }
    return (maxCode + 1).toString().padLeft(6, '0');
  }

  // Генерация следующего 6-значного внутреннего кода (синхронизировано с сервером gusar.tj)
  void _generateInternalCode() {
    final fallbackCode = _calculateNextInternalCode();
    _barcodeCtrl.text = fallbackCode;

    _api.getNextInternalCode().then((serverNextCode) {
      if (!mounted) return;
      if (_selectedType == ProductType.internal) {
        final curVal = int.tryParse(_barcodeCtrl.text.trim()) ?? 0;
        final srvVal = int.tryParse(serverNextCode) ?? 0;
        if (srvVal > curVal || _barcodeCtrl.text.trim().isEmpty) {
          setState(() {
            _barcodeCtrl.text = serverNextCode;
          });
        }
      }
    }).catchError((_) {});
  }

  // Генерация EAN-13 штрихкода
  void _generateEan13() {
    final randomDigits = List.generate(11, (_) => Random().nextInt(10)).join();
    final body = '29$randomDigits'; // префикс внутренней фасовки магазина
    // Расчёт контрольной суммы EAN-13
    int sum = 0;
    for (int i = 0; i < 12; i++) {
      int d = int.parse(body[i]);
      sum += (i % 2 == 0) ? d : d * 3;
    }
    int checkDigit = (10 - (sum % 10)) % 10;
    final fullEan = '$body$checkDigit';

    setState(() {
      _barcodeCtrl.text = fullEan;
    });
  }

  // Расчёт контрольной цифры EAN-13
  String _calculateEanCheckDigit(String code12) {
    if (code12.length != 12) return '0';
    int sum = 0;
    for (int i = 0; i < 12; i++) {
      int d = int.parse(code12[i]);
      sum += (i % 2 == 0) ? d : d * 3;
    }
    int checkDigit = (10 - (sum % 10)) % 10;
    return checkDigit.toString();
  }

  // Автоматический расчёт следующего номера PLU для весов (синхронизировано с базой gusar.tj)
  String _calculateNextPlu() {
    int maxPlu = 0;
    final currentStoreId = _api.currentStoreId;

    for (var p in _api.cachedProducts) {
      if (currentStoreId > 0 && p.storeId > 0 && p.storeId != currentStoreId) {
        continue;
      }

      // СТРОГО только весовые товары (кг / isWeighted / pluCode), никогда не берём article штучных товаров!
      final isWeightItem = p.isWeighted || p.unit == 'кг' || (p.pluCode != null && p.pluCode!.isNotEmpty);
      if (!isWeightItem) continue;

      int? cand;
      // 1. Разрешённый PLU
      if (p.pluCode != null && p.pluCode!.isNotEmpty) {
        cand = int.tryParse(p.pluCode!);
      }
      // 2. Колонка article из базы данных gusar.tj (только для весовых, до 4 цифр)
      if (cand == null && p.article != null && RegExp(r'^\d{1,4}$').hasMatch(p.article!.trim())) {
        cand = int.tryParse(p.article!.trim());
      }
      // 3. Штрихкод весов или короткий числовой код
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

    // Для Мағозаи Арзон (store_id = 2) гарантируем, что нумерация весов начинается после всех 589 зарегистрированных товаров базы
    if (currentStoreId == 2 && maxPlu < 589) {
      maxPlu = 589;
    }

    return (maxPlu + 1).toString();
  }

  // Генерация следующего номера для весов (синхронизировано с сервером gusar.tj)
  void _generateNextPlu() {
    final fallbackPlu = _calculateNextPlu();
    final fallbackNum = int.tryParse(fallbackPlu) ?? 1;
    setState(() {
      _pluCtrl.text = fallbackPlu;
      _barcodeCtrl.text = '20${fallbackNum.toString().padLeft(5, '0')}';
    });
    _api.getNextScalePlu().then((serverNextPlu) {
      if (!mounted) return;
      final scaleBarcode7 = '20${serverNextPlu.toString().padLeft(5, '0')}';
      setState(() {
        _pluCtrl.text = serverNextPlu.toString();
        _barcodeCtrl.text = scaleBarcode7;
      });
    }).catchError((_) {});
  }

  // Выбор фото (встроенная камера 1:1 или галерея) с обрезкой до 1:1 (квадрат)
  Future<void> _pickImage(ImageSource source) async {
    try {
      File? sourceFile;
      if (source == ImageSource.camera) {
        sourceFile = await SquareCameraScreen.capture(context);
      } else {
        final picked = await _picker.pickImage(
          source: source,
          maxWidth: 1600,
          maxHeight: 1600,
          imageQuality: 92,
        );
        if (picked != null) {
          sourceFile = File(picked.path);
        }
      }

      if (sourceFile != null) {
        // Сохраняем во внутреннее хранилище приложения в строгом формате 1:1
        final appDir = await getApplicationDocumentsDirectory();
        final fileName = 'prod_${DateTime.now().millisecondsSinceEpoch}.jpg';
        final targetPath = '${appDir.path}/$fileName';

        final savedImage = await ImageUtils.cropToSquareAndCompress(
          sourceFile,
          targetPath,
          maxSize: 550,
          quality: 80,
          maxKb: 40,
        );

        if (!mounted) return;
        setState(() {
          _imageFile = savedImage;
          _imageRotationTurns = 0;
        });
      }
    } catch (e) {
      if (mounted) {
        TopNotification.showError(context, 'Ошибка при загрузке фото: $e');
      }
    }
  }

  void _showImageSourcePicker() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF1E293B),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'Фотография товара',
                style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 16),
              ListTile(
                leading: const CircleAvatar(
                  backgroundColor: Color(0xFF10B981),
                  child: Icon(Icons.camera_alt_rounded, color: Colors.white),
                ),
                title: const Text('Сделать снимок на камеру (1:1)', style: TextStyle(color: Colors.white)),
                onTap: () {
                  Navigator.pop(ctx);
                  _pickImage(ImageSource.camera);
                },
              ),
              ListTile(
                leading: const CircleAvatar(
                  backgroundColor: Color(0xFF3B82F6),
                  child: Icon(Icons.photo_library_rounded, color: Colors.white),
                ),
                title: const Text('Выбрать из галереи', style: TextStyle(color: Colors.white)),
                onTap: () {
                  Navigator.pop(ctx);
                  _pickImage(ImageSource.gallery);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _rotateImage() {
    setState(() {
      _imageRotationTurns = (_imageRotationTurns + 1) % 4;
    });
    HapticFeedback.selectionClick();
  }

  void _removeImage() {
    setState(() {
      _imageFile = null;
      _imageRotationTurns = 0;
    });
  }

  void _viewFullScreenImage() {
    if (_imageFile == null) return;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => Scaffold(
          backgroundColor: Colors.black,
          appBar: AppBar(
            backgroundColor: Colors.black,
            title: Text(_nameCtrl.text.isNotEmpty ? _nameCtrl.text : 'Фото товара', style: const TextStyle(color: Colors.white)),
            leading: IconButton(
              icon: const Icon(Icons.close, color: Colors.white),
              onPressed: () => Navigator.pop(context),
            ),
          ),
          body: Center(
            child: InteractiveViewer(
              child: RotatedBox(
                quarterTurns: _imageRotationTurns,
                child: Image.file(_imageFile!),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _deleteFileSilently(String? path) {
    if (path == null || path.isEmpty) return;
    try {
      final f = File(path);
      if (f.existsSync()) {
        f.deleteSync();
      }
    } catch (_) {}
  }

  Future<void> _toggleVoiceDictation() async {
    if (_voiceState is VoiceParseProcessing) return;
    if (_voiceState is VoiceParseRecording) {
      await _stopAndParseVoiceRecording();
      return;
    }
    await _startVoiceRecording();
  }

  Future<void> _startVoiceRecording() async {
    try {
      final hasPerm = await _audioRecorder.hasPermission();
      if (!mounted) return;
      if (!hasPerm) {
        setState(() {
          _voiceState = const VoiceParseFailure(
            'Нет доступа к микрофону. Разрешите микрофон в настройках телефона.',
          );
        });
        return;
      }

      final tempDir = await getTemporaryDirectory();
      _deleteFileSilently(_activeRecordingPath);
      final path = '${tempDir.path}/gscan_voice_${DateTime.now().millisecondsSinceEpoch}.m4a';
      _activeRecordingPath = path;

      await _audioRecorder.start(
        const RecordConfig(
          encoder: AudioEncoder.aacLc,
          bitRate: 64000,
          sampleRate: 16000,
        ),
        path: path,
      );
      if (!mounted) return;

      _voiceTimer?.cancel();
      setState(() => _voiceState = const VoiceParseRecording(0));
      _voiceTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (!mounted) {
          timer.cancel();
          return;
        }
        final current = _voiceState;
        if (current is VoiceParseRecording) {
          final nextSec = current.elapsedSeconds + 1;
          if (nextSec >= 20) {
            timer.cancel();
            unawaited(_stopAndParseVoiceRecording());
          } else {
            setState(() => _voiceState = VoiceParseRecording(nextSec));
          }
        } else {
          timer.cancel();
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _voiceState = VoiceParseFailure('Ошибка запуска микрофона: $e');
      });
    }
  }

  Future<void> _stopAndParseVoiceRecording() async {
    _voiceTimer?.cancel();
    String? recordedPath;
    try {
      recordedPath = await _audioRecorder.stop();
    } catch (_) {
      recordedPath = _activeRecordingPath;
    }
    recordedPath ??= _activeRecordingPath;
    if (!mounted) return;

    if (recordedPath == null || recordedPath.isEmpty) {
      setState(() {
        _voiceState = const VoiceParseFailure('Не удалось сохранить аудиозапись');
      });
      return;
    }
    _activeRecordingPath = recordedPath;
    await _parseSavedAudio(recordedPath);
  }

  Future<void> _retryLastVoiceRecording() async {
    final path = _activeRecordingPath;
    if (path == null || path.isEmpty || _voiceState is VoiceParseProcessing) return;
    await _parseSavedAudio(path);
  }

  Future<void> _parseSavedAudio(String recordedPath) async {
    setState(() => _voiceState = const VoiceParseProcessing());

    final result = await _voiceService.transcribeAndParseAudio(recordedPath);
    if (!mounted) return;

    if (result is VoiceParseSuccess) {
      _applyVoiceDraft(result.draft);
      _deleteFileSilently(recordedPath);
      _activeRecordingPath = null;
    }
    setState(() => _voiceState = result);
  }

  void _applyVoiceDraft(VoiceProductDraft draft) {
    if (draft.name != null && draft.name!.isNotEmpty) {
      _nameCtrl.text = draft.name!;
    }
    if (draft.costPrice != null) {
      _costPriceCtrl.text = draft.costPrice!.toStringAsFixed(2);
    }
    if (draft.retailPrice != null) {
      _retailPriceCtrl.text = draft.retailPrice!.toStringAsFixed(2);
    }
    if (draft.wholesalePrice != null) {
      _wholesalePriceCtrl.text = draft.wholesalePrice!.toStringAsFixed(2);
    }
    if (draft.unit != null && _commonUnits.contains(draft.unit)) {
      _selectedUnit = draft.unit!;
    }
    if (draft.productType != null && draft.productType != _selectedType) {
      _selectedType = draft.productType!;
      if (_selectedType == ProductType.weight) {
        _selectedUnit = 'кг';
        if (_pluCtrl.text.trim().isEmpty) {
          _generateNextPlu();
        }
      } else if (_selectedType == ProductType.internal && _barcodeCtrl.text.trim().isEmpty) {
        _generateInternalCode();
      }
    }
    if (draft.category != null && draft.category!.isNotEmpty) {
      _categoryCtrl.text = draft.category!;
    }

    if (draft.costPrice != null &&
        draft.retailPrice != null &&
        draft.retailPrice! < draft.costPrice!) {
      TopNotification.showWarning(
        context,
        'Внимание: цена продажи (${draft.retailPrice!.toStringAsFixed(2)}) ниже закупочной (${draft.costPrice!.toStringAsFixed(2)})! Проверьте цифры.',
      );
    }
  }

  // Сохранение нового товара
  Future<void> _saveProduct() async {
    if (!_formKey.currentState!.validate()) return;

    final name = _nameCtrl.text.trim();
    final costPrice = double.tryParse(_costPriceCtrl.text.replaceAll(',', '.')) ?? 0.0;
    final retailPrice = double.tryParse(_retailPriceCtrl.text.replaceAll(',', '.')) ?? 0.0;
    final wholesalePrice = double.tryParse(_wholesalePriceCtrl.text.replaceAll(',', '.'));

    String finalBarcode = _barcodeCtrl.text.trim();
    if (_selectedType == ProductType.weight) {
      final plu = _pluCtrl.text.trim();
      final pluNum = int.tryParse(plu) ?? int.parse(_calculateNextPlu());
      final raw12 = '20${pluNum.toString().padLeft(5, '0')}00000';
      final check = _calculateEanCheckDigit(raw12);
      finalBarcode = '$raw12$check';
    } else if (_selectedType == ProductType.internal) {
      if (finalBarcode.isEmpty || !RegExp(r'^\d{6}$').hasMatch(finalBarcode)) {
        finalBarcode = _calculateNextInternalCode();
      }
    }

    setState(() => _isSaving = true);

    try {
      File? imageToSave = _imageFile;
      if (imageToSave != null && _imageRotationTurns != 0) {
        final appDir = await getApplicationDocumentsDirectory();
        final rotName = 'rot_prod_${DateTime.now().millisecondsSinceEpoch}.jpg';
        imageToSave = await ImageUtils.cropToSquareAndCompress(
          imageToSave,
          '${appDir.path}/$rotName',
          quarterTurns: _imageRotationTurns,
          maxSize: 550,
          quality: 80,
          maxKb: 40,
        );
      }

      final created = await _api.createProduct(
        name: name,
        barcode: finalBarcode,
        price: retailPrice,
        wholesalePrice: wholesalePrice,
        costPrice: costPrice,
        category: _categoryCtrl.text.trim(),
        productType: _selectedType,
        unit: _selectedUnit,
        pluCode: _pluCtrl.text.trim().isNotEmpty ? _pluCtrl.text.trim() : null,
        localImagePath: imageToSave?.path,
        allowLocalFallback: false,
      );

      setState(() => _isSaving = false);

      if (created == null || created.id <= 0 || created.id >= 100000000) {
        if (mounted) {
          final errMsg = _api.lastCreateProductError ??
              'Не удалось зарегистрировать товар в базе gusar.tj. Проверьте интернет и права доступа.';
          TopNotification.showError(context, errMsg);
        }
        return;
      }

      if (mounted) {
        TopNotification.showSuccess(context, 'Товар "$name" успешно добавлен в базу gusar.tj (ID: ${created.id})!');
        Navigator.pop(context, created);
      }
    } catch (e) {
      setState(() => _isSaving = false);
      if (mounted) {
        TopNotification.showError(context, 'Ошибка сохранения товара: $e');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0F172A), // Slate 900
      appBar: AppBar(
        backgroundColor: const Color(0xFF1E293B),
        elevation: 0,
        title: const Text(
          'Добавление нового товара',
          style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
        ),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_rounded, color: Colors.white),
          onPressed: () => Navigator.pop(context),
        ),
      ),
      body: Form(
        key: _formKey,
        child: ListView(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
          children: [
            // Склад привязки
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: const Color(0xFF1E293B),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.white12),
              ),
              child: Row(
                children: [
                  const Icon(Icons.store_rounded, color: Color(0xFF10B981), size: 20),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Склад привязки товара:', style: TextStyle(color: Colors.white54, fontSize: 11)),
                        Text(_api.currentStoreName, style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600)),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            _VoiceDictationCard(
              state: _voiceState,
              canRetry: _activeRecordingPath != null && _voiceState is VoiceParseFailure,
              onToggle: _toggleVoiceDictation,
              onRetry: _retryLastVoiceRecording,
            ),
            const SizedBox(height: 16),

            // 1. Выбор типа товара
            const Text(
              'Тип товара',
              style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: _buildTypeCard(
                    type: ProductType.barcode,
                    icon: Icons.qr_code_2_rounded,
                    title: 'Штрихкод',
                    subtitle: 'Штучный товар',
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _buildTypeCard(
                    type: ProductType.internal,
                    icon: Icons.tag_rounded,
                    title: 'Внутренний',
                    subtitle: 'Без штрихкода',
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _buildTypeCard(
                    type: ProductType.weight,
                    icon: Icons.scale_rounded,
                    title: 'Весы',
                    subtitle: 'Весовой (кг)',
                  ),
                ),
              ],
            ),
            const SizedBox(height: 20),

            // 2. Фотография товара с возможностью редактирования
            _buildPhotoSection(),
            const SizedBox(height: 20),

            // 3. Название товара
            const Text(
              'Название товара *',
              style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 6),
            TextFormField(
              controller: _nameCtrl,
              style: const TextStyle(color: Colors.white, fontSize: 15),
              decoration: InputDecoration(
                hintText: 'Например: Вода Сиёма 0.5л с газом',
                hintStyle: const TextStyle(color: Colors.white38, fontSize: 13),
                filled: true,
                fillColor: const Color(0xFF1E293B),
                prefixIcon: const Icon(Icons.shopping_bag_outlined, color: Color(0xFF10B981), size: 20),
                suffixIcon: _nameCtrl.text.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.clear, color: Colors.white54, size: 18),
                        onPressed: () => setState(() => _nameCtrl.clear()),
                      )
                    : null,
                contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
              ),
              validator: (val) {
                if (val == null || val.trim().isEmpty) return 'Введите наименование товара';
                if (val.trim().length < 2) return 'Название слишком короткое';
                return null;
              },
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 20),

            // 4. Идентификация (Штрихкод / Внутренний код / Весы)
            _buildIdentificationSection(),
            const SizedBox(height: 20),

            // 5. Цены (Себестоимость и Розница)
            _buildPricingSection(),
            const SizedBox(height: 20),

            // 6. Единица измерения и Категория
            _buildUnitAndCategorySection(),
            const SizedBox(height: 32),

            // 7. Кнопка создания товара
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF10B981),
                padding: const EdgeInsets.symmetric(vertical: 16),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                elevation: 4,
              ),
              onPressed: _isSaving ? null : _saveProduct,
              child: _isSaving
                  ? const SizedBox(
                      height: 22,
                      width: 22,
                      child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2.5),
                    )
                  : const Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.add_task_rounded, color: Colors.white, size: 20),
                        SizedBox(width: 8),
                        Text(
                          'Сохранить товар в каталог',
                          style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.bold),
                        ),
                      ],
                    ),
            ),
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }

  // Карточка выбора типа товара
  Widget _buildTypeCard({
    required ProductType type,
    required IconData icon,
    required String title,
    required String subtitle,
  }) {
    final isSelected = _selectedType == type;

    return GestureDetector(
      onTap: () {
        setState(() {
          _selectedType = type;
          if (type == ProductType.weight) {
            _selectedUnit = 'кг';
            if (_pluCtrl.text.isEmpty) _generateNextPlu();
          } else if (type == ProductType.internal) {
            if (_selectedUnit == 'кг') _selectedUnit = 'шт';
            if (_barcodeCtrl.text.isEmpty || !RegExp(r'^\d{6}$').hasMatch(_barcodeCtrl.text)) {
              _generateInternalCode();
            }
          } else if (_selectedUnit == 'кг') {
            _selectedUnit = 'шт';
          }
        });
        HapticFeedback.selectionClick();
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 8),
        decoration: BoxDecoration(
          color: isSelected ? const Color(0xFF10B981).withOpacity(0.15) : const Color(0xFF1E293B),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: isSelected ? const Color(0xFF10B981) : Colors.white12,
            width: isSelected ? 2 : 1,
          ),
        ),
        child: Column(
          children: [
            Icon(
              icon,
              color: isSelected ? const Color(0xFF10B981) : Colors.white60,
              size: 26,
            ),
            const SizedBox(height: 6),
            Text(
              title,
              style: TextStyle(
                color: isSelected ? Colors.white : Colors.white70,
                fontSize: 12,
                fontWeight: FontWeight.bold,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 2),
            Text(
              subtitle,
              style: TextStyle(
                color: isSelected ? const Color(0xFF34D399) : Colors.white38,
                fontSize: 9,
              ),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }

  // Секция фото с возможностями редактирования
  Widget _buildPhotoSection() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            const Text(
              'Фотография товара',
              style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.bold),
            ),
            if (_imageFile != null)
              TextButton.icon(
                onPressed: _showImageSourcePicker,
                icon: const Icon(Icons.refresh_rounded, color: Color(0xFF10B981), size: 16),
                label: const Text('Заменить', style: TextStyle(color: Color(0xFF10B981), fontSize: 12)),
              ),
          ],
        ),
        const SizedBox(height: 6),
        if (_imageFile == null)
          GestureDetector(
            onTap: _showImageSourcePicker,
            child: Container(
              height: 120,
              width: double.infinity,
              decoration: BoxDecoration(
                color: const Color(0xFF1E293B),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: Colors.white12, style: BorderStyle.solid),
              ),
              child: const Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  CircleAvatar(
                    backgroundColor: Color(0xFF0F172A),
                    radius: 24,
                    child: Icon(Icons.add_a_photo_rounded, color: Color(0xFF10B981), size: 22),
                  ),
                  SizedBox(height: 8),
                  Text(
                    'Добавить фото товара',
                    style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600),
                  ),
                  SizedBox(height: 2),
                  Text(
                    'Сделайте снимок на камеру или выберите из галереи',
                    style: TextStyle(color: Colors.white38, fontSize: 11),
                  ),
                ],
              ),
            ),
          )
        else
          Container(
            decoration: BoxDecoration(
              color: const Color(0xFF1E293B),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: const Color(0xFF10B981).withOpacity(0.5)),
            ),
            child: Column(
              children: [
                // Превью фото
                ClipRRect(
                  borderRadius: const BorderRadius.vertical(top: Radius.circular(13)),
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      GestureDetector(
                        onTap: _viewFullScreenImage,
                        child: Container(
                          height: 180,
                          width: double.infinity,
                          color: Colors.black,
                          child: RotatedBox(
                            quarterTurns: _imageRotationTurns,
                            child: Image.file(_imageFile!, fit: BoxFit.contain),
                          ),
                        ),
                      ),
                      Positioned(
                        bottom: 8,
                        right: 8,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                          decoration: BoxDecoration(
                            color: Colors.black.withOpacity(0.7),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.zoom_in_rounded, color: Colors.white70, size: 14),
                              SizedBox(width: 4),
                              Text('Нажмите для зума', style: TextStyle(color: Colors.white70, fontSize: 10)),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                // Панель инструментов редактирования фото
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceAround,
                    children: [
                      TextButton.icon(
                        onPressed: _rotateImage,
                        icon: const Icon(Icons.rotate_right_rounded, color: Colors.white70, size: 18),
                        label: const Text('Повернуть', style: TextStyle(color: Colors.white70, fontSize: 12)),
                      ),
                      Container(height: 20, width: 1, color: Colors.white12),
                      TextButton.icon(
                        onPressed: _showImageSourcePicker,
                        icon: const Icon(Icons.camera_alt_outlined, color: Colors.white70, size: 18),
                        label: const Text('Переснять', style: TextStyle(color: Colors.white70, fontSize: 12)),
                      ),
                      Container(height: 20, width: 1, color: Colors.white12),
                      TextButton.icon(
                        onPressed: _removeImage,
                        icon: const Icon(Icons.delete_outline_rounded, color: Colors.redAccent, size: 18),
                        label: const Text('Удалить', style: TextStyle(color: Colors.redAccent, fontSize: 12)),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  // Секция идентификации в зависимости от выбранного типа
  Widget _buildIdentificationSection() {
    switch (_selectedType) {
      case ProductType.barcode:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text(
                  'Штрихкод товара *',
                  style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.bold),
                ),
                TextButton.icon(
                  onPressed: _generateEan13,
                  icon: const Icon(Icons.auto_awesome, color: Color(0xFF34D399), size: 14),
                  label: const Text('Сгенерировать EAN', style: TextStyle(color: Color(0xFF34D399), fontSize: 11)),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: TextFormField(
                    controller: _barcodeCtrl,
                    keyboardType: TextInputType.number,
                    style: const TextStyle(color: Colors.white, fontSize: 14, fontFamily: 'monospace'),
                    decoration: InputDecoration(
                      hintText: '4820000112233...',
                      hintStyle: const TextStyle(color: Colors.white38, fontSize: 13),
                      filled: true,
                      fillColor: const Color(0xFF1E293B),
                      prefixIcon: const Icon(Icons.qr_code_rounded, color: Color(0xFF10B981), size: 20),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
                    ),
                    validator: (val) {
                      if (_selectedType == ProductType.barcode && (val == null || val.trim().isEmpty)) {
                        return 'Введите или отсканируйте штрихкод';
                      }
                      return null;
                    },
                    onChanged: (val) {
                      if (val.length >= 8) _checkDuplicateBarcode(val);
                    },
                  ),
                ),
                const SizedBox(width: 10),
                ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF10B981),
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                  onPressed: _scanBarcode,
                  icon: const Icon(Icons.camera_alt_rounded, color: Colors.white, size: 18),
                  label: const Text('Скан', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                ),
              ],
            ),
          ],
        );

      case ProductType.internal:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text(
                  'Внутренний код (6 цифр) *',
                  style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.bold),
                ),
                TextButton.icon(
                  onPressed: _generateInternalCode,
                  icon: const Icon(Icons.auto_awesome, color: Color(0xFF34D399), size: 14),
                  label: const Text('Следующий код', style: TextStyle(color: Color(0xFF34D399), fontSize: 11)),
                ),
              ],
            ),
            const SizedBox(height: 6),
            TextFormField(
              controller: _barcodeCtrl,
              keyboardType: TextInputType.number,
              inputFormatters: [
                FilteringTextInputFormatter.digitsOnly,
                LengthLimitingTextInputFormatter(6),
              ],
              style: const TextStyle(color: Colors.white, fontSize: 16, fontFamily: 'monospace', fontWeight: FontWeight.bold, letterSpacing: 2.0),
              decoration: InputDecoration(
                hintText: '100001',
                hintStyle: const TextStyle(color: Colors.white38, fontSize: 14),
                helperText: 'Ровно 6 цифр (система определяет следующий код автоматически)',
                helperStyle: const TextStyle(color: Color(0xFF34D399), fontSize: 11),
                filled: true,
                fillColor: const Color(0xFF1E293B),
                prefixIcon: const Icon(Icons.tag_rounded, color: Color(0xFF10B981), size: 20),
                contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
              ),
              validator: (val) {
                if (_selectedType == ProductType.internal) {
                  if (val == null || val.trim().isEmpty) return 'Введите 6-значный внутренний код';
                  if (!RegExp(r'^\d{6}$').hasMatch(val.trim())) return 'Внутренний код должен состоять ровно из 6 цифр';
                }
                return null;
              },
            ),
          ],
        );

      case ProductType.weight:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text(
                  'Код товара на весах (PLU) *',
                  style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.bold),
                ),
                TextButton.icon(
                  onPressed: _generateNextPlu,
                  icon: const Icon(Icons.auto_awesome, color: Color(0xFF34D399), size: 14),
                  label: const Text('Следующий PLU', style: TextStyle(color: Color(0xFF34D399), fontSize: 11)),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  flex: 2,
                  child: TextFormField(
                    controller: _pluCtrl,
                    keyboardType: TextInputType.number,
                    inputFormatters: [
                      FilteringTextInputFormatter.digitsOnly,
                      LengthLimitingTextInputFormatter(5),
                    ],
                    style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
                    decoration: InputDecoration(
                      hintText: '1, 2, 3...',
                      hintStyle: const TextStyle(color: Colors.white38, fontSize: 13),
                      helperText: 'Весовых в базе: ${_api.getWeightProductsCount()} • След: ${_calculateNextPlu()}',
                      helperStyle: const TextStyle(color: Color(0xFF34D399), fontSize: 11),
                      filled: true,
                      fillColor: const Color(0xFF1E293B),
                      prefixIcon: const Icon(Icons.scale_rounded, color: Color(0xFF10B981), size: 20),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
                    ),
                    validator: (val) {
                      if (_selectedType == ProductType.weight) {
                        if (val == null || val.trim().isEmpty) return 'Укажите номер PLU';
                        final num = int.tryParse(val.trim());
                        if (num == null || num < 1) return 'PLU должен быть от 1 и выше';
                      }
                      return null;
                    },
                    onChanged: (val) {
                      final parsed = int.tryParse(val.trim());
                      if (parsed != null && parsed >= 1) {
                        final raw12 = '20${parsed.toString().padLeft(5, '0')}00000';
                        final check = _calculateEanCheckDigit(raw12);
                        setState(() {
                          _barcodeCtrl.text = '$raw12$check';
                        });
                      }
                    },
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 3,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                    decoration: BoxDecoration(
                      color: const Color(0xFF1E293B),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Формат штрихкода весов:', style: TextStyle(color: Colors.white54, fontSize: 10)),
                        Text(
                          _barcodeCtrl.text.isNotEmpty ? '${_barcodeCtrl.text.substring(0, min(7, _barcodeCtrl.text.length))}WWWWWC' : '20XXXXXWWWWWC',
                          style: const TextStyle(color: Color(0xFF34D399), fontSize: 12, fontFamily: 'monospace', fontWeight: FontWeight.bold),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ],
        );
    }
  }

  // Секция цен: Закупка и Розничная цена рядом (крупные), ниже явная карточка Маржи/Наценки и Оптовая цена
  Widget _buildPricingSection() {
    final cost = double.tryParse(_costPriceCtrl.text.replaceAll(',', '.').trim()) ?? 0.0;
    final retail = double.tryParse(_retailPriceCtrl.text.replaceAll(',', '.').trim()) ?? 0.0;
    final profit = retail - cost;
    final bool hasBoth = cost > 0 && retail > 0;
    final double markupPct = hasBoth ? ((retail - cost) / cost) * 100.0 : 0.0;
    final double marginPct = hasBoth ? ((retail - cost) / retail) * 100.0 : 0.0;
    final bool isLoss = hasBoth && profit < 0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Цены и маржа',
          style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Закупка (себестоимость)
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Закупка (себест.)', style: TextStyle(color: Colors.white60, fontSize: 11, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 4),
                  TextFormField(
                    controller: _costPriceCtrl,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    style: const TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.bold),
                    decoration: InputDecoration(
                      hintText: '0.00',
                      hintStyle: const TextStyle(color: Colors.white38),
                      suffixText: 'TJS',
                      suffixStyle: const TextStyle(color: Colors.white54, fontSize: 12),
                      filled: true,
                      fillColor: const Color(0xFF1E293B),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 15),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
                    ),
                    onChanged: (_) => setState(() {}),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            // Розничная цена (продажа) — крупная, рядом с закупкой!
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Розничная цена *', style: TextStyle(color: Color(0xFF34D399), fontSize: 11, fontWeight: FontWeight.bold)),
                  const SizedBox(height: 4),
                  TextFormField(
                    controller: _retailPriceCtrl,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    style: const TextStyle(color: Color(0xFF10B981), fontSize: 17, fontWeight: FontWeight.bold),
                    decoration: InputDecoration(
                      hintText: '0.00',
                      hintStyle: const TextStyle(color: Colors.white38),
                      suffixText: 'TJS',
                      suffixStyle: const TextStyle(color: Color(0xFF10B981), fontSize: 12, fontWeight: FontWeight.bold),
                      filled: true,
                      fillColor: const Color(0xFF1E293B),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 15),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                        borderSide: BorderSide(color: const Color(0xFF10B981).withOpacity(0.45), width: 1.2),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                        borderSide: const BorderSide(color: Color(0xFF10B981), width: 1.8),
                      ),
                      errorBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                        borderSide: const BorderSide(color: Colors.redAccent, width: 1.2),
                      ),
                      focusedErrorBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                        borderSide: const BorderSide(color: Colors.redAccent, width: 1.5),
                      ),
                    ),
                    validator: (val) {
                      final price = double.tryParse((val ?? '').replaceAll(',', '.')) ?? 0;
                      if (price <= 0) return 'Укажите розничную цену';
                      return null;
                    },
                    onChanged: (_) => setState(() {}),
                  ),
                ],
              ),
            ),
          ],
        ),
        if (hasBoth) ...[
          const SizedBox(height: 10),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: isLoss
                  ? const Color(0xFFEF4444).withOpacity(0.16)
                  : const Color(0xFF10B981).withOpacity(0.14),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: isLoss
                    ? const Color(0xFFEF4444).withOpacity(0.5)
                    : const Color(0xFF10B981).withOpacity(0.4),
              ),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Row(
                  children: [
                    Icon(
                      isLoss ? Icons.warning_amber_rounded : Icons.trending_up_rounded,
                      color: isLoss ? const Color(0xFFF87171) : const Color(0xFF34D399),
                      size: 18,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      'Наценка: ${markupPct >= 0 ? '+' : ''}${markupPct.toStringAsFixed(1)}%',
                      style: TextStyle(
                        color: isLoss ? const Color(0xFFFCA5A5) : const Color(0xFF34D399),
                        fontSize: 13,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
                Text(
                  'Маржа: ${marginPct.toStringAsFixed(1)}% (${profit >= 0 ? '+' : ''}${profit.toStringAsFixed(2)} TJS)',
                  style: TextStyle(
                    color: isLoss ? const Color(0xFFFCA5A5) : Colors.white,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 12),
        // Оптовая цена (опционально)
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Оптовая цена (необязательно)', style: TextStyle(color: Colors.white54, fontSize: 11)),
            const SizedBox(height: 4),
            TextFormField(
              controller: _wholesalePriceCtrl,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              style: const TextStyle(color: Color(0xFF38BDF8), fontSize: 15, fontWeight: FontWeight.w600),
              decoration: InputDecoration(
                hintText: '0.00',
                hintStyle: const TextStyle(color: Colors.white38),
                suffixText: 'TJS',
                suffixStyle: const TextStyle(color: Color(0xFF38BDF8), fontSize: 12),
                filled: true,
                fillColor: const Color(0xFF1E293B),
                contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
              ),
              onChanged: (_) => setState(() {}),
            ),
          ],
        ),
      ],
    );
  }

  // Единица измерения и категория
  Widget _buildUnitAndCategorySection() {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Единица измерения
        Expanded(
          flex: 2,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('Единица изм.', style: TextStyle(color: Colors.white54, fontSize: 11)),
              const SizedBox(height: 4),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                decoration: BoxDecoration(
                  color: const Color(0xFF1E293B),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    value: _selectedUnit,
                    dropdownColor: const Color(0xFF1E293B),
                    style: const TextStyle(color: Colors.white, fontSize: 14),
                    icon: const Icon(Icons.arrow_drop_down, color: Colors.white54),
                    isExpanded: true,
                    items: _commonUnits.map((u) {
                      return DropdownMenuItem(value: u, child: Text(u));
                    }).toList(),
                    onChanged: _selectedType == ProductType.weight
                        ? null // Для весового всегда кг
                        : (val) {
                            if (val != null) setState(() => _selectedUnit = val);
                          },
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 12),
        // Категория
        Expanded(
          flex: 3,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('Категория товара', style: TextStyle(color: Colors.white54, fontSize: 11)),
              const SizedBox(height: 4),
              TextFormField(
                controller: _categoryCtrl,
                style: const TextStyle(color: Colors.white, fontSize: 14),
                decoration: InputDecoration(
                  hintText: 'Общая',
                  hintStyle: const TextStyle(color: Colors.white38),
                  filled: true,
                  fillColor: const Color(0xFF1E293B),
                  contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _VoiceDictationCard extends StatelessWidget {
  final VoiceParseState state;
  final bool canRetry;
  final VoidCallback onToggle;
  final VoidCallback onRetry;

  const _VoiceDictationCard({
    required this.state,
    required this.canRetry,
    required this.onToggle,
    required this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    final bool isRecording = state is VoiceParseRecording;
    final bool isProcessing = state is VoiceParseProcessing;
    final VoiceParseState current = state;

    Color borderColor = Colors.white12;
    Color bgColor = const Color(0xFF1E293B);
    if (isRecording) {
      borderColor = const Color(0xFFEF4444);
      bgColor = const Color(0xFF450A0A);
    } else if (current is VoiceParseSuccess) {
      borderColor = const Color(0xFF10B981);
    } else if (current is VoiceParseFailure) {
      borderColor = const Color(0xFFF59E0B);
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: borderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              InkWell(
                onTap: isProcessing ? null : onToggle,
                borderRadius: BorderRadius.circular(10),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: isRecording
                        ? const Color(0xFFEF4444)
                        : isProcessing
                            ? const Color(0xFF334155)
                            : const Color(0xFF2563EB),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (isProcessing)
                        const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      else
                        Icon(
                          isRecording ? Icons.stop_rounded : Icons.mic_rounded,
                          color: Colors.white,
                          size: 18,
                        ),
                      const SizedBox(width: 6),
                      Text(
                        isRecording
                            ? 'Стоп (${(current as VoiceParseRecording).elapsedSeconds}с)'
                            : isProcessing
                                ? 'Распознаём...'
                                : 'Голосом',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  isRecording
                      ? 'Назовите товар, закупку и продажу...'
                      : isProcessing
                          ? 'Заполняем поля формы...'
                          : 'Продиктуйте название и цены (напр. «Кола 1л, харид 8, фурӯш 11»)',
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
              ),
            ],
          ),
          if (current is VoiceParseSuccess) ...[
            const SizedBox(height: 8),
            Text(
              current.draft.transcript != null
                  ? 'Распознано: «${current.draft.transcript}» — проверьте цифры перед сохранением!'
                  : 'Поля заполнены — обязательно проверьте цены перед сохранением!',
              style: const TextStyle(color: Color(0xFF34D399), fontSize: 11),
            ),
          ] else if (current is VoiceParseFailure) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: Text(
                    current.message,
                    style: const TextStyle(color: Color(0xFFFBBF24), fontSize: 11),
                  ),
                ),
                if (canRetry) ...[
                  const SizedBox(width: 8),
                  TextButton.icon(
                    onPressed: onRetry,
                    style: TextButton.styleFrom(
                      foregroundColor: Colors.white,
                      backgroundColor: const Color(0xFFD97706),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    icon: const Icon(Icons.refresh_rounded, size: 14),
                    label: const Text('Повторить', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600)),
                  ),
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }
}
