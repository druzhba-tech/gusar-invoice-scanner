import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Сервис долговременного локального хранения фотографий GScan.
/// Гарантирует хранение снимков накладных, актов расхождений и товаров
/// в защищённой папке приложения ровно [kPhotoRetentionDays] дней (3 месяца),
/// после чего безопасно очищает устаревшие файлы (не затрагивая несинхронизированные черновики).
class PhotoRetentionService {
  static final PhotoRetentionService _instance = PhotoRetentionService._internal();
  factory PhotoRetentionService() => _instance;
  PhotoRetentionService._internal();

  static const int kPhotoRetentionDays = 90;
  static const String _storageFolderName = 'gscan_photos_90d';

  Future<Directory> _getPhotosDir() async {
    final appDir = await getApplicationDocumentsDirectory();
    final photosDir = Directory(p.join(appDir.path, _storageFolderName));
    if (!await photosDir.exists()) {
      await photosDir.create(recursive: true);
    }
    return photosDir;
  }

  /// Копирует снимок из временного кэша Android (`image_picker`) в постоянное
  /// хранилище приложения со сроком хранения 90 дней (3 месяца).
  /// Если файл уже находится в постоянной папке или не существует — безопасно возвращает исходный путь.
  Future<String> persistPhoto(String sourcePath, {String prefix = 'inv'}) async {
    final trimmed = sourcePath.trim();
    if (trimmed.isEmpty || trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      return trimmed;
    }
    if (trimmed.startsWith('data:image')) {
      return trimmed;
    }

    try {
      final srcFile = File(trimmed);
      if (!await srcFile.exists()) return trimmed;

      final photosDir = await _getPhotosDir();
      final normalizedSrc = p.normalize(srcFile.absolute.path);
      final normalizedDir = p.normalize(photosDir.absolute.path);
      if (normalizedSrc.startsWith(normalizedDir)) {
        return trimmed;
      }

      final extRaw = p.extension(trimmed).toLowerCase();
      final ext = (extRaw == '.png' || extRaw == '.webp' || extRaw == '.pdf' || extRaw == '.jpeg' || extRaw == '.jpg')
          ? extRaw
          : '.jpg';
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final baseName = p.basenameWithoutExtension(trimmed).replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
      final shortBase = baseName.length > 24 ? baseName.substring(0, 24) : baseName;
      final destPath = p.join(photosDir.path, '${prefix}_${stamp}_$shortBase$ext');
      final copied = await srcFile.copy(destPath);
      return copied.path;
    } catch (e) {
      debugPrint('[PhotoRetentionService] persistPhoto warning ($trimmed): $e');
      return trimmed;
    }
  }

  Future<List<String>> persistPhotos(List<String> sourcePaths, {String prefix = 'inv'}) async {
    final List<String> result = [];
    for (final raw in sourcePaths) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;
      result.add(await persistPhoto(trimmed, prefix: prefix));
    }
    return result;
  }

  /// Удаляет локальные фото старше [maxAgeDays] дней (по умолчанию 90 дней = 3 месяца).
  /// Файлы, перечисленные в [protectedPaths] (например, страницы несинхронизированных черновиков),
  /// НИКОГДА не удаляются.
  Future<int> pruneExpiredPhotos({
    Set<String> protectedPaths = const <String>{},
    int maxAgeDays = kPhotoRetentionDays,
  }) async {
    int deletedCount = 0;
    final cutoff = DateTime.now().subtract(Duration(days: maxAgeDays));
    final normalizedProtected = protectedPaths
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .map((s) => p.normalize(File(s).absolute.path))
        .toSet();

    Future<void> cleanDir(Directory dir, {bool onlyGscanPrefixes = false}) async {
      if (!await dir.exists()) return;
      try {
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is! File) continue;
          final name = p.basename(entity.path);
          if (onlyGscanPrefixes) {
            final isManagedPhoto = name.startsWith('inv_photo_') ||
                name.startsWith('prod_') ||
                name.startsWith('rot_') ||
                name.startsWith('disc_');
            if (!isManagedPhoto) continue;
          }
          final normalized = p.normalize(entity.absolute.path);
          if (normalizedProtected.contains(normalized)) continue;
          try {
            final stat = await entity.stat();
            if (stat.modified.isBefore(cutoff)) {
              await entity.delete();
              deletedCount++;
            }
          } catch (e) {
            debugPrint('[PhotoRetentionService] prune file warning ($name): $e');
          }
        }
      } catch (e) {
        debugPrint('[PhotoRetentionService] cleanDir warning (${dir.path}): $e');
      }
    }

    try {
      final photosDir = await _getPhotosDir();
      await cleanDir(photosDir, onlyGscanPrefixes: false);

      final appDir = await getApplicationDocumentsDirectory();
      await cleanDir(appDir, onlyGscanPrefixes: true);
    } catch (e) {
      debugPrint('[PhotoRetentionService] pruneExpiredPhotos warning: $e');
    }

    if (deletedCount > 0) {
      debugPrint('[PhotoRetentionService] Deleted $deletedCount expired photos (> $maxAgeDays days).');
    }
    return deletedCount;
  }
}
