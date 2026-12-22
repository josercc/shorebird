import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/archive_analysis/archive_differ.dart';
import 'package:shorebird_cli/src/archive_analysis/file_set_diff.dart';

/// {@template ohos_archive_differ}
/// Diffs two HarmonyOS `.app` / `.hap` archives for patch-time precheck.
///
/// Nested `.hap` / `.hsp` entries are flattened as `outer!inner/path` so
/// native / asset / Dart (libapp) changes are visible even when only the
/// outer `.app` CRC would otherwise change.
///
/// Ignored (expected every rebuild): signatures, pack metadata, version-only
/// `module.json`.
/// {@endtemplate}
class OhosArchiveDiffer extends ArchiveDiffer {
  /// {@macro ohos_archive_differ}
  const OhosArchiveDiffer();

  static final _ignoredBasenames = {
    'module.json',
    'pack.info',
    'pac.json',
    'rpcid.sc',
    'resources.index',
  };

  static bool _isIgnoredPath(String filePath) {
    final norm = filePath.replaceAll(r'\', '/');
    final base = p.basename(norm.contains('!') ? norm.split('!').last : norm);
    if (_ignoredBasenames.contains(base)) return true;
    if (norm.contains('/META-INF/')) return true;
    if (base.endsWith('.p7b') || base.endsWith('.p12')) return true;
    return false;
  }

  @override
  bool isAssetFilePath(String filePath) {
    if (_isIgnoredPath(filePath)) return false;
    final path = filePath.replaceAll(r'\', '/').toLowerCase();
    if (path.contains('flutter_assets/')) return true;
    if (path.contains('/resources/') &&
        (path.contains('/media/') || path.contains('/rawfile/'))) {
      return true;
    }
    const assetExt = {
      '.png',
      '.jpg',
      '.jpeg',
      '.webp',
      '.gif',
      '.svg',
      '.json',
      '.mp3',
      '.mp4',
      '.ttf',
      '.otf',
    };
    final ext = p.extension(path);
    if (assetExt.contains(ext) && !path.endsWith('module.json')) {
      // Assets under resources/ or flutter_assets already covered; also catch
      // loose media at hap root.
      if (path.contains('/resources/') || path.contains('flutter_assets/')) {
        return true;
      }
    }
    return false;
  }

  @override
  bool isDartFilePath(String filePath) {
    if (_isIgnoredPath(filePath)) return false;
    final path = filePath.replaceAll(r'\', '/').toLowerCase();
    return path.endsWith('libapp.so') ||
        path.endsWith('hotfix.dbc') ||
        path.endsWith('kernel_blob.bin') ||
        path.endsWith('app.so');
  }

  @override
  bool isNativeFilePath(String filePath) {
    if (_isIgnoredPath(filePath)) return false;
    if (isDartFilePath(filePath) || isAssetFilePath(filePath)) return false;
    final path = filePath.replaceAll(r'\', '/').toLowerCase();
    if (path.endsWith('.so')) return true;
    if (path.endsWith('.abc')) return true;
    if (path.contains('/ets/') || path.endsWith('.ets')) return true;
    if (path.endsWith('.cpp') ||
        path.endsWith('.c') ||
        path.endsWith('.h') ||
        path.endsWith('.cc')) {
      return true;
    }
    // Permission / ability config outside ignored module.json basename cases.
    if (path.endsWith('module.json5') || path.endsWith('config.json')) {
      return true;
    }
    return false;
  }

  @override
  Future<FileSetDiff> changedFiles(
    String oldArchivePath,
    String newArchivePath,
  ) async {
    return FileSetDiff.fromPathHashes(
      oldPathHashes: await fileHashes(File(oldArchivePath)),
      newPathHashes: await fileHashes(File(newArchivePath)),
    );
  }

  @override
  Future<PathHashes> fileHashes(File archive) async {
    return Isolate.run(() {
      final out = <String, String>{};
      void addBytes(String key, List<int> bytes) {
        if (_isIgnoredPath(key)) return;
        out[key] = sha256.convert(bytes).toString();
      }

      void walkZip(List<int> bytes, {String prefix = ''}) {
        final decoded = ZipDecoder().decodeBytes(bytes);
        for (final file in decoded.files) {
          if (!file.isFile) continue;
          final name = file.name.replaceAll(r'\', '/');
          final key = prefix.isEmpty ? name : '$prefix!$name';
          final content = file.content as List<int>;
          final lower = name.toLowerCase();
          if (lower.endsWith('.hap') || lower.endsWith('.hsp')) {
            walkZip(content, prefix: key);
          } else {
            addBytes(key, content);
          }
        }
      }

      final rootBytes = File(archive.path).readAsBytesSync();
      final lowerPath = archive.path.toLowerCase();
      if (lowerPath.endsWith('.hap') || lowerPath.endsWith('.hsp')) {
        walkZip(rootBytes);
      } else if (lowerPath.endsWith('.app') || lowerPath.endsWith('.zip')) {
        walkZip(rootBytes);
      } else {
        // Fallback: treat as opaque blob.
        addBytes(p.basename(archive.path), rootBytes);
      }
      return out;
    });
  }

  /// Permission names from nested `module.json` (hashing ignores that file so
  /// version bumps do not look like native diffs).
  static Set<String> permissionKeysFromApp(File app) {
    final keys = <String>{};
    try {
      final root = ZipDecoder().decodeBytes(app.readAsBytesSync());
      for (final file in root.files) {
        if (!file.isFile) continue;
        final name = file.name.toLowerCase();
        if (!(name.endsWith('.hap') || name.endsWith('.hsp'))) continue;
        final hap = ZipDecoder().decodeBytes(file.content as List<int>);
        for (final inner in hap.files) {
          if (inner.name != 'module.json') continue;
          final mod = jsonDecode(utf8.decode(inner.content as List<int>));
          if (mod is! Map) continue;
          final module = mod['module'];
          if (module is Map && module['requestPermissions'] is List) {
            for (final p in module['requestPermissions'] as List) {
              if (p is Map && p['name'] != null) {
                keys.add(p['name'].toString());
              } else if (p is String) {
                keys.add(p);
              }
            }
          }
        }
      }
    } on Object {
      // Best-effort only.
    }
    return keys;
  }
}
