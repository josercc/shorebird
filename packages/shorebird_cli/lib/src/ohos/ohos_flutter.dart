import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/artifact_manager.dart';
import 'package:shorebird_cli/src/checksum_checker.dart';
import 'package:shorebird_cli/src/flutterpatch_mirrors.dart';
import 'package:shorebird_cli/src/http_client/http_client.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/ohos/ohos_engine_catalog.dart';
import 'package:shorebird_cli/src/ohos/ohos_flutter_pin.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_process.dart';
import 'package:shorebird_cli/src/third_party/flutter_tools/lib/flutter_tools.dart';

/// A reference to an [OhosFlutter] instance.
final ohosFlutterRef = create(OhosFlutter.new);

/// The [OhosFlutter] instance available in the current zone.
OhosFlutter get ohosFlutter => read(ohosFlutterRef);

/// Manages HarmonyOS Flutter-OH SDK roots + hotfix engine installs.
///
/// Separate from ShorebirdFlutter: Android/iOS use Shorebird's Flutter fork;
/// OHOS uses the community CPF SDK plus an engine zip from
/// FlutterpatchMirrors.engineCdnBaseUrl (`ohos-engine/...`).
class OhosFlutter {
  /// CPF Flutter-OH git remote (community SDK, no hotfix engine).
  static const cpfFlutterGitUrl =
      'https://gitcode.com/CPF-Flutter/flutter_flutter.git';

  /// Public thin-repo raw base (pins under `versions/`).
  static const metaRepoRawBase =
      'https://raw.githubusercontent.com/josercc/flutter_ohos/main';

  /// Built-in pins used when the thin-repo is unreachable.
  static final List<OhosFlutterPin> bundledPins = [
    const OhosFlutterPin(
      pinId: '3.41.9',
      flutterVersion: '3.41.9+ohos-1.0.4-hotfix',
      communityTag: '3.41.9+ohos-1.0.4',
      engineRev: '78525a9665babf1ab638df2e82e6e027136aa5b8',
      artifactPath:
          'ohos-engine/78525a9665babf1ab638df2e82e6e027136aa5b8/'
          'ohos-arm64-release.zip',
      zipSha256:
          '6fa6a129a9fe81b43adbcfb0e25046975c89076b7cb88a4d12c487022bdf30b7',
      zipSize: 25181866,
      deliveryId: 's184-mixin-bc-20261222',
    ),
  ];

  /// Engine CDN base for OHOS zips (never use `FLUTTER_STORAGE_BASE_URL`).
  String get engineCdnBaseUrl => FlutterpatchMirrors.engineCdnBaseUrl;

  /// File storing the active OHOS version label (`communityTag`).
  File get ohosFlutterVersionFile {
    return File(
      p.join(
        shorebirdEnv.shorebirdRoot.path,
        'bin',
        'internal',
        'ohos_flutter.version',
      ),
    );
  }

  /// File storing the absolute path to the active OHOS Flutter SDK root.
  File get ohosFlutterRootFile {
    return File(
      p.join(
        shorebirdEnv.shorebirdRoot.path,
        'bin',
        'internal',
        'ohos_flutter.root',
      ),
    );
  }

  /// Currently selected OHOS version label, if any.
  String? get currentVersion {
    final file = ohosFlutterVersionFile;
    if (!file.existsSync()) return null;
    final value = file.readAsStringSync().trim();
    return value.isEmpty ? null : value;
  }

  /// Currently selected OHOS Flutter SDK root, if configured and present.
  Directory? get currentFlutterRoot {
    final file = ohosFlutterRootFile;
    if (!file.existsSync()) return null;
    final value = file.readAsStringSync().trim();
    if (value.isEmpty) return null;
    final dir = Directory(value);
    return dir.existsSync() ? dir : null;
  }

  /// Persist [version] + [flutterRoot] as the default OHOS Flutter selection.
  void use({required String version, required Directory flutterRoot}) {
    final versionFile = ohosFlutterVersionFile;
    versionFile.parent.createSync(recursive: true);
    versionFile.writeAsStringSync('${version.trim()}\n', flush: true);

    final rootFile = ohosFlutterRootFile;
    rootFile.parent.createSync(recursive: true);
    rootFile.writeAsStringSync('${flutterRoot.absolute.path}\n', flush: true);
  }

  /// Lists available OHOS pins (remote index + bundled fallback).
  Future<List<OhosFlutterPin>> listPins() async {
    final byId = <String, OhosFlutterPin>{
      for (final pin in bundledPins) pin.pinId: pin,
    };

    try {
      final ids = await _fetchIndexIds();
      for (final id in ids) {
        try {
          final pin = await fetchPin(id);
          byId[pin.pinId] = pin;
        } on Exception catch (error) {
          logger.detail('Skip ohos pin $id: $error');
        }
      }
    } on Exception catch (error) {
      logger.detail('ohos pin index unavailable, using bundled pins: $error');
    }

    final pins = byId.values.toList()
      ..sort((a, b) => a.pinId.compareTo(b.pinId));
    return pins;
  }

  /// Resolves [versionArg] to a pin (bundled or remote).
  Future<OhosFlutterPin?> resolvePin(String versionArg) async {
    final query = versionArg.trim();
    if (query.isEmpty) return null;

    for (final pin in bundledPins) {
      if (pin.matches(query)) return pin;
    }

    // Treat bare x.y.z as pin id.
    final pinId = _looksLikePinId(query) ? query : null;
    if (pinId != null) {
      try {
        return await fetchPin(pinId);
      } on Exception catch (error) {
        logger.detail('Remote pin $pinId failed: $error');
      }
    }

    // Scan remote index for communityTag / flutterVersion matches.
    try {
      final pins = await listPins();
      for (final pin in pins) {
        if (pin.matches(query)) return pin;
      }
    } on Exception catch (error) {
      logger.detail('ohos listPins during resolve failed: $error');
    }
    return null;
  }

  /// Fetches `versions/<pinId>.json` from the thin repo.
  Future<OhosFlutterPin> fetchPin(String pinId) async {
    final uri = Uri.parse('$metaRepoRawBase/versions/$pinId.json');
    final response = await httpClient.get(uri);
    if (response.statusCode != 200) {
      throw Exception(
        'Failed to fetch ohos pin $pinId '
        '(HTTP ${response.statusCode})',
      );
    }
    return OhosFlutterPin.fromJsonString(response.body, pinId: pinId);
  }

  /// Default cache root for a community tag under the flutterpatch install.
  Directory defaultSdkDirectory(OhosFlutterPin pin) {
    return Directory(
      p.join(
        shorebirdEnv.shorebirdRoot.path,
        'bin',
        'cache',
        'flutter_ohos',
        pin.communityTag,
      ),
    );
  }

  /// Resolves where the community SDK should live.
  Directory resolveFlutterRoot({
    required OhosFlutterPin pin,
    String? flutterRootArg,
  }) {
    final fromArg = flutterRootArg?.trim();
    if (fromArg != null && fromArg.isNotEmpty) {
      return Directory(fromArg).absolute;
    }
    final fromEnv = Platform.environment['FLUTTER_ROOT']?.trim();
    if (fromEnv != null && fromEnv.isNotEmpty) {
      return Directory(fromEnv).absolute;
    }
    final current = currentFlutterRoot;
    if (current != null) return current.absolute;
    return defaultSdkDirectory(pin);
  }

  /// Ensures the CPF Flutter-OH SDK exists at [flutterRoot] (clone if needed).
  Future<Directory> ensureCommunitySdk({
    required OhosFlutterPin pin,
    required Directory flutterRoot,
  }) async {
    final flutterBin = flutterBinaryFor(flutterRoot);
    if (flutterBin.existsSync()) {
      return flutterRoot;
    }

    if (flutterRoot.existsSync()) {
      final leftover = flutterRoot.listSync(followLinks: false);
      if (leftover.isNotEmpty) {
        throw Exception(
          'Flutter root exists but has no bin/flutter: ${flutterRoot.path}\n'
          'Pass --flutter-root to a valid CPF SDK, or remove the directory.',
        );
      }
    } else {
      flutterRoot.parent.createSync(recursive: true);
    }

    final progress = logger.progress(
      'Cloning CPF Flutter-OH ${pin.communityTag}',
    );
    try {
      final result = await process.run('git', [
        'clone',
        '--depth',
        '1',
        '--branch',
        pin.communityTag,
        cpfFlutterGitUrl,
        flutterRoot.path,
      ], useVendedFlutter: false);
      if (result.exitCode != 0) {
        throw Exception(
          'git clone failed (rc=${result.exitCode}): '
          '${result.stderr}',
        );
      }
      if (!flutterBin.existsSync()) {
        throw Exception(
          'Clone finished but bin/flutter missing at ${flutterRoot.path}',
        );
      }
      progress.complete('Cloned CPF Flutter-OH ${pin.communityTag}');
    } on Exception catch (error) {
      progress.fail('Clone failed: $error');
      rethrow;
    }
    return flutterRoot;
  }

  /// Downloads the hotfix engine zip and installs it into [flutterRoot].
  Future<void> installEngine({
    required OhosFlutterPin pin,
    required Directory flutterRoot,
    bool force = false,
  }) async {
    final cacheDir = Directory(
      p.join(
        flutterRoot.path,
        'bin',
        'cache',
        'artifacts',
        'engine',
        'ohos-arm64-release',
      ),
    );
    final libflutter = File(p.join(cacheDir.path, 'libflutter.so'));
    if (libflutter.existsSync() && !force) {
      final existingRev = _readEngineOhosVersion(flutterRoot);
      if (existingRev == pin.engineRev) {
        logger.info(
          'OHOS engine ${pin.engineRev} already installed '
          '(pass --force to reinstall).',
        );
        return;
      }
    }

    final signed = pin.downloadUrl?.trim();
    final zipUrl = (signed != null && signed.isNotEmpty)
        ? Uri.parse(signed)
        : Uri.parse('$engineCdnBaseUrl/${pin.artifactPath}');
    logger
      ..info(
        (signed != null && signed.isNotEmpty)
            ? 'Engine download: Appwrite signed URL'
            : 'Engine CDN: $engineCdnBaseUrl',
      )
      ..detail('Downloading $zipUrl');

    final zipFile = await artifactManager.downloadWithProgressUpdates(
      zipUrl,
      message: 'Downloading OHOS engine ${pin.engineRev}',
    );

    if (pin.zipSha256.isNotEmpty) {
      if (!checksumChecker.checkFile(zipFile, pin.zipSha256)) {
        final actual = sha256.convert(zipFile.readAsBytesSync()).toString();
        throw Exception(
          'OHOS engine sha256 mismatch\n'
          '  expected: ${pin.zipSha256}\n'
          '  actual:   $actual',
        );
      }
      logger.info('OK sha256 ${pin.zipSha256}');
    } else {
      logger.warn('Pin zipSha256 empty — skip checksum');
    }

    final extractDir = Directory.systemTemp.createTempSync(
      'flutterpatch_ohos_engine_',
    );
    try {
      await artifactManager.extractZip(
        zipFile: zipFile,
        outputDirectory: extractDir,
      );

      final src = _resolveEngineSource(extractDir);
      if (force && cacheDir.existsSync()) {
        cacheDir.deleteSync(recursive: true);
      }
      cacheDir.createSync(recursive: true);
      await _copyDirectory(src, cacheDir);

      File(p.join(cacheDir.path, 'flutterpatch_ohos_pin.json'))
          .writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert(pin.toJson()),
      );

      final internal = Directory(p.join(flutterRoot.path, 'bin', 'internal'))
        ..createSync(recursive: true);
      File(p.join(internal.path, 'engine.ohos.version'))
          .writeAsStringSync('${pin.engineRev}\n');
      File(p.join(cacheDir.path, '.engine_rev'))
          .writeAsStringSync('${pin.engineRev}\n');
    } finally {
      if (extractDir.existsSync()) {
        extractDir.deleteSync(recursive: true);
      }
      if (zipFile.existsSync()) {
        zipFile.deleteSync();
      }
    }
  }

  /// Full install: resolve SDK root, ensure CPF checkout, install engine zip.
  Future<({OhosFlutterPin pin, Directory flutterRoot})> install({
    required String versionArg,
    String? flutterRootArg,
    bool force = false,
  }) async {
    final pin = await resolvePin(versionArg);
    if (pin == null) {
      throw Exception(
        'OHOS version "$versionArg" not found. '
        'Run `flutterpatch flutter versions list --ohos`.',
      );
    }

    final flutterRoot = resolveFlutterRoot(
      pin: pin,
      flutterRootArg: flutterRootArg,
    );
    await ensureCommunitySdk(pin: pin, flutterRoot: flutterRoot);
    await installEngine(pin: pin, flutterRoot: flutterRoot, force: force);
    return (pin: pin, flutterRoot: flutterRoot);
  }

  /// Compare local engine fingerprint to the published pin / CDN manifest.
  ///
  /// When local `engine.ohos.version` (and optional so sha) differs from the
  /// remote target, downloads and installs before returning. Optionally
  /// mirrors `libflutter.so` into [workspace]/output/engine_delivery` so
  /// `demo_user_build.sh` picks it up via `LATEST`.
  Future<OhosEngineSyncResult> ensureEngineUpToDate({
    String? versionArg,
    String? flutterRootArg,
    String? engineRevOverride,
    Directory? workspace,
    bool skip = false,
    bool force = false,
  }) async {
    if (skip) {
      logger.info('OHOS engine update skipped (--skip-engine-update).');
      return const OhosEngineSyncResult(
        status: OhosEngineSyncStatus.skipped,
      );
    }

    final resolvedVersion = (versionArg?.trim().isNotEmpty ?? false)
        ? versionArg!.trim()
        : (currentVersion ?? bundledPins.first.pinId);

    final resolvedPin = await resolvePin(resolvedVersion);
    if (resolvedPin == null) {
      throw Exception(
        'OHOS version "$resolvedVersion" not found. '
        'Run `flutterpatch flutter versions list --ohos` or set '
        'ohos.flutter_version / ohos.engine_revision in shorebird.yaml.',
      );
    }
    var pin = resolvedPin;

    try {
      pin = await fetchPin(pin.pinId);
    } on Exception catch (error) {
      logger.detail('ohos pin refresh failed, using resolved pin: $error');
    }

    final overrideRev = engineRevOverride?.trim();
    // Prefer Appwrite (tenant_id from control_api → signed URL). Fall back to
    // thin-repo / CDN only when catalog resolve fails non-auth.
    var usedAppwrite = false;
    try {
      pin = await OhosEngineCatalog().fetchLatestPin(
        flutterVersion: pin.flutterVersion,
        engineRev: overrideRev,
        basePin: pin,
      );
      usedAppwrite = true;
    } on ProcessExit {
      rethrow;
    } on Exception catch (error) {
      logger.warn(
        'Appwrite ohos engine unavailable, falling back to thin-repo/CDN: '
        '$error',
      );
    }

    if (!usedAppwrite) {
      if (overrideRev != null && overrideRev.isNotEmpty) {
        pin = await _pinForEngineRev(base: pin, engineRev: overrideRev);
      } else {
        pin = await _enrichPinFromCdnManifest(pin);
      }
    }

    final flutterRoot = resolveFlutterRoot(
      pin: pin,
      flutterRootArg: flutterRootArg,
    );

    final localRev = _readEngineOhosVersion(flutterRoot);
    final localSo = File(
      p.join(
        flutterRoot.path,
        'bin',
        'cache',
        'artifacts',
        'engine',
        'ohos-arm64-release',
        'libflutter.so',
      ),
    );
    final localSoSha = localSo.existsSync()
        ? sha256.convert(localSo.readAsBytesSync()).toString()
        : null;

    final expectedSoSha = pin.libflutterSha256;
    final revMatch = localRev == pin.engineRev;
    final soMatch = expectedSoSha == null ||
        expectedSoSha.isEmpty ||
        localSoSha == expectedSoSha;

    if (!force && revMatch && soMatch && localSo.existsSync()) {
      logger.info(
        'OHOS engine up to date: ${pin.engineRev}'
        '${localSoSha != null ? ' (so=$localSoSha)' : ''}',
      );
      if (workspace != null) {
        await mirrorEngineToWorkspace(
          flutterRoot: flutterRoot,
          workspace: workspace,
          engineRev: pin.engineRev,
        );
      }
      return OhosEngineSyncResult(
        status: OhosEngineSyncStatus.upToDate,
        pin: pin,
        flutterRoot: flutterRoot,
        localEngineRev: localRev,
      );
    }

    final reason = force
        ? 'forced'
        : (!revMatch
            ? 'local=${localRev ?? "(none)"} remote=${pin.engineRev}'
            : 'libflutter sha mismatch');
    logger.info('OHOS engine update required ($reason)');

    await ensureCommunitySdk(pin: pin, flutterRoot: flutterRoot);
    await installEngine(pin: pin, flutterRoot: flutterRoot, force: true);

    if (workspace != null) {
      await mirrorEngineToWorkspace(
        flutterRoot: flutterRoot,
        workspace: workspace,
        engineRev: pin.engineRev,
      );
    }

    return OhosEngineSyncResult(
      status: OhosEngineSyncStatus.updated,
      pin: pin,
      flutterRoot: flutterRoot,
      localEngineRev: localRev,
    );
  }

  /// Copy installed libflutter into workspace engine_delivery for build scripts.
  Future<void> mirrorEngineToWorkspace({
    required Directory flutterRoot,
    required Directory workspace,
    required String engineRev,
  }) async {
    final src = File(
      p.join(
        flutterRoot.path,
        'bin',
        'cache',
        'artifacts',
        'engine',
        'ohos-arm64-release',
        'libflutter.so',
      ),
    );
    if (!src.existsSync()) {
      logger.warn('mirror skipped: missing ${src.path}');
      return;
    }
    final destDir = Directory(
      p.join(workspace.path, 'output', 'engine_delivery', engineRev),
    )..createSync(recursive: true);
    final dest = File(p.join(destDir.path, 'libflutter.so'));
    src.copySync(dest.path);
    File(p.join(workspace.path, 'output', 'engine_delivery', 'LATEST'))
        .writeAsStringSync('$engineRev\n', flush: true);
    File(p.join(destDir.path, '.engine_rev'))
        .writeAsStringSync('$engineRev\n', flush: true);
    logger.info(
      'Mirrored libflutter.so → ${dest.path} (LATEST=$engineRev)',
    );
  }

  Future<OhosFlutterPin> _pinForEngineRev({
    required OhosFlutterPin base,
    required String engineRev,
  }) async {
    final artifactPath = 'ohos-engine/$engineRev/ohos-arm64-release.zip';
    var zipSha = '';
    String? libflutterSha;
    try {
      final manifest = await fetchCdnEngineManifest(engineRev);
      zipSha = (manifest['zipSha256'] as String?)?.trim() ?? '';
      final files = manifest['files'];
      if (files is Map && files['libflutter.so'] is Map) {
        libflutterSha =
            ((files['libflutter.so'] as Map)['sha256'] as String?)?.trim();
      }
    } on Exception catch (error) {
      logger.detail('CDN manifest for $engineRev unavailable: $error');
    }
    return OhosFlutterPin(
      pinId: base.pinId,
      flutterVersion: base.flutterVersion,
      communityTag: base.communityTag,
      engineRev: engineRev,
      artifactPath: artifactPath,
      zipSha256: zipSha.isNotEmpty ? zipSha : base.zipSha256,
      zipSize: base.zipSize,
      deliveryId: base.deliveryId,
      note: base.note,
      libflutterSha256: libflutterSha,
    );
  }

  Future<OhosFlutterPin> _enrichPinFromCdnManifest(OhosFlutterPin pin) async {
    try {
      final manifest = await fetchCdnEngineManifest(pin.engineRev);
      final zipSha = (manifest['zipSha256'] as String?)?.trim() ?? '';
      String? libflutterSha;
      final files = manifest['files'];
      if (files is Map && files['libflutter.so'] is Map) {
        libflutterSha =
            ((files['libflutter.so'] as Map)['sha256'] as String?)?.trim();
      }
      final artifact = (manifest['artifactPath'] as String?)?.trim();
      return OhosFlutterPin(
        pinId: pin.pinId,
        flutterVersion: pin.flutterVersion,
        communityTag: pin.communityTag,
        engineRev: pin.engineRev,
        artifactPath: (artifact != null && artifact.isNotEmpty)
            ? artifact
            : pin.artifactPath,
        zipSha256: zipSha.isNotEmpty ? zipSha : pin.zipSha256,
        zipSize: manifest['zipSize'] is int
            ? manifest['zipSize'] as int
            : pin.zipSize,
        deliveryId: pin.deliveryId,
        note: pin.note,
        libflutterSha256: libflutterSha ?? pin.libflutterSha256,
        downloadUrl: pin.downloadUrl,
      );
    } on Exception catch (error) {
      logger.detail('CDN enrich skipped: $error');
      return pin;
    }
  }

  /// Fetches `ohos-engine/<rev>/manifest.json` from the engine CDN.
  Future<Map<String, dynamic>> fetchCdnEngineManifest(String engineRev) async {
    final uri = Uri.parse(
      '$engineCdnBaseUrl/ohos-engine/$engineRev/manifest.json',
    );
    final response = await httpClient.get(uri);
    if (response.statusCode != 200) {
      throw Exception(
        'engine manifest HTTP ${response.statusCode} '
        'for $uri',
      );
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('engine manifest must be an object');
    }
    return decoded;
  }

  /// Absolute path to the flutter binary under [flutterRoot].
  File flutterBinaryFor(Directory flutterRoot) {
    final name = Platform.isWindows ? 'flutter.bat' : 'flutter';
    return File(p.join(flutterRoot.path, 'bin', name));
  }

  Future<List<String>> _fetchIndexIds() async {
    final uri = Uri.parse('$metaRepoRawBase/versions/index.json');
    final response = await httpClient.get(uri);
    if (response.statusCode != 200) {
      throw Exception('index HTTP ${response.statusCode}');
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('index.json must be an object');
    }
    final versions = decoded['versions'];
    if (versions is! List) {
      throw const FormatException('index.json missing versions list');
    }
    return [
      for (final item in versions)
        if (item is String && item.trim().isNotEmpty) item.trim(),
    ];
  }

  static bool _looksLikePinId(String query) {
    // e.g. 3.41.9 — not a community tag with +ohos
    return RegExp(r'^\d+\.\d+\.\d+$').hasMatch(query);
  }

  static String? _readEngineOhosVersion(Directory flutterRoot) {
    final file = File(
      p.join(flutterRoot.path, 'bin', 'internal', 'engine.ohos.version'),
    );
    if (!file.existsSync()) return null;
    final value = file.readAsStringSync().trim();
    return value.isEmpty ? null : value;
  }

  static Directory _resolveEngineSource(Directory extractDir) {
    final direct = File(p.join(extractDir.path, 'libflutter.so'));
    if (direct.existsSync()) return extractDir;
    final nested = Directory(p.join(extractDir.path, 'ohos-arm64-release'));
    if (File(p.join(nested.path, 'libflutter.so')).existsSync()) {
      return nested;
    }
    throw Exception(
      'OHOS engine zip missing libflutter.so under ${extractDir.path}',
    );
  }

  static Future<void> _copyDirectory(Directory src, Directory dest) async {
    dest.createSync(recursive: true);
    await for (final entity in src.list(recursive: true, followLinks: false)) {
      final relative = p.relative(entity.path, from: src.path);
      final targetPath = p.join(dest.path, relative);
      if (entity is Directory) {
        Directory(targetPath).createSync(recursive: true);
      } else if (entity is File) {
        File(targetPath).parent.createSync(recursive: true);
        entity.copySync(targetPath);
      }
    }
  }
}

/// Outcome of [OhosFlutter.ensureEngineUpToDate].
enum OhosEngineSyncStatus {
  /// `--skip-engine-update`.
  skipped,

  /// Local rev/sha already matches remote.
  upToDate,

  /// Downloaded and installed a newer/different engine.
  updated,
}

/// Result payload for engine sync.
class OhosEngineSyncResult {
  /// Creates a sync result.
  const OhosEngineSyncResult({
    required this.status,
    this.pin,
    this.flutterRoot,
    this.localEngineRev,
  });

  /// What happened.
  final OhosEngineSyncStatus status;

  /// Pin that was targeted (null when skipped before resolve).
  final OhosFlutterPin? pin;

  /// Flutter-OH root used.
  final Directory? flutterRoot;

  /// Previous local engine rev before sync.
  final String? localEngineRev;
}
