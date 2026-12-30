import 'dart:async';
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
import 'package:shorebird_cli/src/ohos/ohos_hotfix_pipeline.dart';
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

  /// Whether host `bin/cache/dart-sdk` matches Flutter-OH `engine.ohos.stamp`.
  ///
  /// Mirrors the readiness check in Flutter-OH `update_dart_sdk.sh`.
  static bool isHostDartSdkReady(Directory flutterRoot) {
    final dartName = Platform.isWindows ? 'dart.exe' : 'dart';
    final dartBin = File(
      p.join(flutterRoot.path, 'bin', 'cache', 'dart-sdk', 'bin', dartName),
    );
    if (!dartBin.existsSync()) return false;

    final ohosStamp = File(
      p.join(flutterRoot.path, 'bin', 'cache', 'engine.ohos.stamp'),
    );
    final dartStamp = File(
      p.join(flutterRoot.path, 'bin', 'cache', 'engine-dart-sdk.stamp'),
    );
    if (!ohosStamp.existsSync() || !dartStamp.existsSync()) return false;

    return ohosStamp.readAsStringSync().trim() ==
        dartStamp.readAsStringSync().trim();
  }

  /// Downloads / refreshes the host Dart SDK **before** `flutter build`, as its
  /// own progress step (so it is not hidden under "Building ohos release").
  ///
  /// Flutter-OH's bash entrypoint runs `update_dart_sdk.sh` lazily inside the
  /// first `flutter` invocation; with `Process.run` that output is buffered
  /// until the whole build finishes.
  Future<void> ensureHostDartSdk(Directory flutterRoot) async {
    await restoreCommunityEngineOhosVersion(flutterRoot);
    await _runUpdateEngineVersion(flutterRoot);

    if (isHostDartSdkReady(flutterRoot)) {
      logger.detail('Flutter-OH Dart SDK up to date at ${flutterRoot.path}');
      return;
    }

    final script = File(
      p.join(flutterRoot.path, 'bin', 'internal', 'update_dart_sdk.sh'),
    );
    if (!script.existsSync()) {
      throw Exception(
        'Missing update_dart_sdk.sh under ${flutterRoot.path}. '
        'Re-run: flutterpatch flutter use <version> --ohos',
      );
    }

    final cacheDir = Directory(p.join(flutterRoot.path, 'bin', 'cache'))
      ..createSync(recursive: true);

    final progress = logger.progress('Downloading Flutter-OH Dart SDK');
    Timer? zipPoll;
    try {
      zipPoll = Timer.periodic(const Duration(milliseconds: 500), (_) {
        final zips = cacheDir
            .listSync(followLinks: false)
            .whereType<File>()
            .where(
              (f) => p.basename(f.path).startsWith('dart-sdk-') &&
                  f.path.endsWith('.zip'),
            )
            .toList();
        if (zips.isEmpty) return;
        zips.sort(
          (a, b) => b.statSync().modified.compareTo(a.statSync().modified),
        );
        final bytes = zips.first.lengthSync();
        progress.update(
          'Downloading Flutter-OH Dart SDK ${formatByteSize(bytes)}',
        );
      });

      final proc = await Process.start(
        'bash',
        [script.path],
        workingDirectory: flutterRoot.path,
        environment: {
          ...Platform.environment,
          'FLUTTER_ROOT': flutterRoot.path,
        },
      );

      final interesting = RegExp(
        'Downloading |dart-sdk-url:|Failed to retrieve|corrupt|'
        'Building flutter tool',
        caseSensitive: false,
      );
      void handleLine(String line) {
        final trimmed = line.trimRight();
        if (trimmed.isEmpty) return;
        if (interesting.hasMatch(trimmed)) {
          // Keep the dedicated Dart SDK step visible (do not bury under build).
          progress.update(trimmed);
        } else {
          logger.detail(trimmed);
        }
      }

      final stdoutDone = proc.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(handleLine)
          .asFuture<void>();
      final stderrDone = proc.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(handleLine)
          .asFuture<void>();

      final code = await proc.exitCode;
      await Future.wait<void>([stdoutDone, stderrDone]);
      if (code != 0) {
        throw Exception(
          'update_dart_sdk.sh failed (rc=$code) for ${flutterRoot.path}',
        );
      }
      if (!isHostDartSdkReady(flutterRoot)) {
        throw Exception(
          'Dart SDK still missing after update_dart_sdk.sh under '
          '${flutterRoot.path}',
        );
      }
      progress.complete('Flutter-OH Dart SDK ready');
    } on Object catch (error) {
      progress.fail('Flutter-OH Dart SDK download failed: $error');
      rethrow;
    } finally {
      zipPoll?.cancel();
    }
  }

  Future<void> _runUpdateEngineVersion(Directory flutterRoot) async {
    final script = File(
      p.join(flutterRoot.path, 'bin', 'internal', 'update_engine_version.sh'),
    );
    if (!script.existsSync()) return;
    final result = await process.run(
      'bash',
      [script.path],
      workingDirectory: flutterRoot.path,
      environment: {
        ...Platform.environment,
        'FLUTTER_ROOT': flutterRoot.path,
      },
      useVendedFlutter: false,
    );
    if (result.exitCode != 0) {
      logger.warn(
        'update_engine_version.sh failed (rc=${result.exitCode}): '
        '${result.stderr}',
      );
    }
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
      final existingRev = _readInstalledHotfixEngineRev(flutterRoot);
      if (existingRev == pin.engineRev) {
        logger.info(
          'OHOS engine ${pin.engineRev} already installed '
          '(pass --force to reinstall).',
        );
        // Still undo any prior overwrite of community engine.ohos.version so
        // Flutter-OH `update_dart_sdk.sh` does not 404 on Huawei OBS.
        await restoreCommunityEngineOhosVersion(flutterRoot);
        // CDN zips ship community `arm64_v8a_*.har` alongside hotfix
        // `libflutter.so`. Packaging consumes the HAR — wire every time.
        wireHotfixLibflutterIntoNativeHars(flutterRoot);
        patchAutofillForHostSdk(flutterRoot: flutterRoot);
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

      // Hotfix engine rev lives only under the artifact tree. Never write it
      // to bin/internal/engine.ohos.version — Flutter-OH copies that file into
      // engine.ohos.stamp and then tries to download host dart-sdk from
      // Huawei OBS at that hash (which we do not publish).
      File(p.join(cacheDir.path, '.engine_rev'))
          .writeAsStringSync('${pin.engineRev}\n');
      await restoreCommunityEngineOhosVersion(flutterRoot);
      // Flutter-OH copies `arm64_v8a_release.har` into the app, not the loose
      // `libflutter.so`. Inject hotfix so into native HARs after install.
      wireHotfixLibflutterIntoNativeHars(flutterRoot);
      patchAutofillForHostSdk(flutterRoot: flutterRoot);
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
    String? localEnginePath,
    String? localGenSnapshotPath,
    Uri? baseUrlOverride,
  }) async {
    final local = localEnginePath?.trim();
    // Local overlay skips Appwrite; same path as sync/release engine gate.
    if (local != null && local.isNotEmpty) {
      final basePin = await resolvePin(versionArg);
      if (basePin == null) {
        throw Exception(
          'OHOS version "$versionArg" not found. '
          'Run `flutterpatch flutter versions list --ohos`.',
        );
      }
      final flutterRoot = resolveFlutterRoot(
        pin: basePin,
        flutterRootArg: flutterRootArg,
      );
      await ensureCommunitySdk(pin: basePin, flutterRoot: flutterRoot);
      final result = await installLocalEngine(
        localEnginePath: local,
        flutterRoot: flutterRoot,
        genSnapshotPath: localGenSnapshotPath,
        versionLabel: basePin.flutterVersion,
      );
      return (
        pin: result.pin ?? basePin,
        flutterRoot: result.flutterRoot ?? flutterRoot,
      );
    }

    // Prefer Appwrite (control_api tenant → meta_ota_ohos_engine latest),
    // same as `flutter sync --ohos` / release|patch engine gate.
    final result = await ensureEngineUpToDate(
      versionArg: versionArg,
      flutterRootArg: flutterRootArg,
      force: force,
      baseUrlOverride: baseUrlOverride,
    );
    final pin = result.pin;
    final flutterRoot = result.flutterRoot;
    if (pin == null || flutterRoot == null) {
      throw Exception(
        'OHOS install failed to resolve engine pin for "$versionArg".',
      );
    }
    return (pin: pin, flutterRoot: flutterRoot);
  }

  /// Overlay a local ninja/out (or packed) engine onto the SDK artifact cache.
  ///
  /// Intended for fast hotfix iteration: rebuild `out/ab_dyn/libflutter.so`
  /// (+ matching `clang_arm64/gen_snapshot`), then point
  /// `--local-engine` / `FLUTTERPATCH_LOCAL_ENGINE` at that dir so
  /// `release|patch|flutter sync --ohos` skips CDN and replaces
  /// `bin/cache/artifacts/engine/ohos-arm64-release/{libflutter.so,
  /// darwin-x64/gen_snapshot}` in place (HARs kept and re-wired).
  ///
  /// Accepted [localEnginePath] shapes:
  /// - `out/ab_dyn` (contains `libflutter.so`, optional `clang_arm64/gen_snapshot`)
  /// - packed `ohos-arm64-release` dir (contains `libflutter.so` + `darwin-x64/`)
  /// - path to `libflutter.so` itself
  /// - path to `ohos-arm64-release.zip` (extracted then overlaid)
  Future<OhosEngineSyncResult> installLocalEngine({
    required String localEnginePath,
    required Directory flutterRoot,
    String? genSnapshotPath,
    Directory? workspace,
    String? versionLabel,
  }) async {
    final resolved = await _resolveLocalEngineArtifacts(
      localEnginePath: localEnginePath,
      genSnapshotPath: genSnapshotPath,
    );
    try {
      final soBytes = resolved.libflutter.readAsBytesSync();
      if (!_bytesContainAscii(soBytes, 'DartHotfix_PrepareEx')) {
        throw Exception(
          'Local libflutter.so lacks DartHotfix_PrepareEx — refusing install '
          '(${resolved.libflutter.path}). Rebuild ab_dyn with hotfix exports.',
        );
      }

      final engineRev = sha256.convert(soBytes).toString();
      final cacheDir = Directory(
        p.join(
          flutterRoot.path,
          'bin',
          'cache',
          'artifacts',
          'engine',
          'ohos-arm64-release',
        ),
      )..createSync(recursive: true);

      // Overlay only — keep existing HARs from a prior CDN install.
      resolved.libflutter.copySync(p.join(cacheDir.path, 'libflutter.so'));
      if (resolved.genSnapshot != null) {
        final destGs = File(
          p.join(cacheDir.path, 'darwin-x64', 'gen_snapshot'),
        );
        destGs.parent.createSync(recursive: true);
        resolved.genSnapshot!.copySync(destGs.path);
        // Match typical SDK perms for host tools.
        try {
          Process.runSync('chmod', ['+x', destGs.path]);
        } on Object {
          // ignore: non-posix hosts
        }
      } else {
        logger.warn(
          'No local gen_snapshot found next to libflutter.so. '
          'Pass --local-gen-snapshot or keep ab_dyn/clang_arm64/gen_snapshot; '
          'mismatch → Wrong full snapshot version at runtime.',
        );
      }

      // Optional: copy native HARs when the local tree already has them
      // (packed zip / ohos-arm64-release dir). ab_dyn alone has none.
      for (final name in [
        'arm64_v8a_release.har',
        'arm64_v8a_profile.har',
        'arm64_v8a_debug.har',
        'flutter.har',
        'flutter_embedding_release.har',
      ]) {
        final src = resolved.companionFile(name);
        if (src == null) continue;
        src.copySync(p.join(cacheDir.path, name));
      }

      File(p.join(cacheDir.path, '.engine_rev'))
          .writeAsStringSync('$engineRev\n', flush: true);
      File(p.join(cacheDir.path, 'flutterpatch_ohos_pin.json'))
          .writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert({
          'pinId': versionLabel ?? 'local',
          'flutterVersion': versionLabel ?? 'local',
          'engineRev': engineRev,
          'source': 'local-engine',
          'libflutterPath': resolved.libflutter.path,
          if (resolved.genSnapshot != null)
            'genSnapshotPath': resolved.genSnapshot!.path,
        }),
        flush: true,
      );

      await restoreCommunityEngineOhosVersion(flutterRoot);
      wireHotfixLibflutterIntoNativeHars(flutterRoot);
      patchAutofillForHostSdk(flutterRoot: flutterRoot);

      if (workspace != null) {
        await mirrorEngineToWorkspace(
          flutterRoot: flutterRoot,
          workspace: workspace,
          engineRev: engineRev,
        );
      }

      logger.info(
        'Installed local OHOS engine → $engineRev\n'
        '  libflutter: ${resolved.libflutter.path}\n'
        '  cache:      ${cacheDir.path}',
      );

      return OhosEngineSyncResult(
        status: OhosEngineSyncStatus.updated,
        pin: OhosFlutterPin(
          pinId: versionLabel ?? 'local',
          flutterVersion: versionLabel ?? 'local',
          communityTag: versionLabel ?? 'local',
          engineRev: engineRev,
          artifactPath: 'local://${resolved.libflutter.path}',
          zipSha256: '',
          libflutterSha256: engineRev,
          note: 'local-engine',
        ),
        flutterRoot: flutterRoot,
        localEngineRev: engineRev,
      );
    } finally {
      resolved.cleanup();
    }
  }

  /// Compare local engine fingerprint to the published pin / CDN manifest.
  ///
  /// When local hotfix engine rev (and optional so sha) differs from the
  /// remote target, downloads and installs before returning. Optionally
  /// mirrors `libflutter.so` into [workspace]/output/engine_delivery` so
  /// `demo_user_build.sh` picks it up via `LATEST`.
  ///
  /// When [localEnginePath] (or `FLUTTERPATCH_LOCAL_ENGINE`) is set, skips
  /// CDN/Appwrite and overlays that build onto the SDK artifact cache.
  Future<OhosEngineSyncResult> ensureEngineUpToDate({
    String? versionArg,
    String? flutterRootArg,
    String? engineRevOverride,
    String? localEnginePath,
    String? localGenSnapshotPath,
    Directory? workspace,
    Uri? baseUrlOverride,
    bool skip = false,
    bool force = false,
  }) async {
    if (skip) {
      logger.info('OHOS engine update skipped (--skip-engine-update).');
      return const OhosEngineSyncResult(
        status: OhosEngineSyncStatus.skipped,
      );
    }

    final localPath = (localEnginePath?.trim().isNotEmpty ?? false)
        ? localEnginePath!.trim()
        : Platform.environment['FLUTTERPATCH_LOCAL_ENGINE']?.trim();
    if (localPath != null && localPath.isNotEmpty) {
      final resolvedVersion = (versionArg?.trim().isNotEmpty ?? false)
          ? versionArg!.trim()
          : (currentVersion ?? bundledPins.first.pinId);
      final resolvedPin = await resolvePin(resolvedVersion);
      final flutterRoot = resolveFlutterRoot(
        pin: resolvedPin ?? bundledPins.first,
        flutterRootArg: flutterRootArg,
      );
      final gs = (localGenSnapshotPath?.trim().isNotEmpty ?? false)
          ? localGenSnapshotPath!.trim()
          : Platform.environment['FLUTTERPATCH_LOCAL_GEN_SNAPSHOT']?.trim();
      logger.info('OHOS engine: using local build ($localPath)');
      return installLocalEngine(
        localEnginePath: localPath,
        flutterRoot: flutterRoot,
        genSnapshotPath: gs,
        workspace: workspace,
        versionLabel: resolvedPin?.flutterVersion ?? resolvedVersion,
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
        '`.flutterpatchrc` ohos.flutter / `flutterpatch flutter use --ohos`.',
      );
    }
    // Use the locally resolved pin; engine freshness comes from Appwrite /
    // CDN below. Do not refresh from the GitHub thin-repo (often unreachable
    // and only produced noisy "ohos pin refresh failed" logs).
    var pin = resolvedPin;

    final overrideRev = engineRevOverride?.trim();
    // Prefer Appwrite (tenant_id from control_api → signed URL). Fall back to
    // thin-repo / CDN only when catalog resolve fails non-auth.
    var usedAppwrite = false;
    try {
      pin = await OhosEngineCatalog(baseUrlOverride: baseUrlOverride)
          .fetchLatestPin(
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

    // Undo accidental hotfix overwrites of community engine.ohos.version even
    // when the engine zip itself is already current.
    await restoreCommunityEngineOhosVersion(flutterRoot);

    final localRev = _readInstalledHotfixEngineRev(flutterRoot);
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
      // Up-to-date only checked loose so + rev. Native HARs may still be the
      // community payload from the original zip — wire before packaging.
      wireHotfixLibflutterIntoNativeHars(flutterRoot);
      patchAutofillForHostSdk(flutterRoot: flutterRoot);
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

  /// Injects the installed hotfix `libflutter.so` into native engine HARs.
  ///
  /// Flutter-OH packaging copies `arm64_v8a_<mode>.har` (gzip+tar) into the
  /// app via ohpm. CDN engine zips often ship a community HAR next to a
  /// hotfix loose `.so`, so release would otherwise embed a non-hotfix
  /// engine (`DartHotfix_PrepareEx` missing).
  ///
  /// Uses `python3` + stdlib `tarfile` because OHOS HARs are not reliably
  /// decoded by `package:archive`'s TarDecoder (UTF-8 / pax edge cases).
  void wireHotfixLibflutterIntoNativeHars(Directory flutterRoot) {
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
    final soFile = File(p.join(cacheDir.path, 'libflutter.so'));
    if (!soFile.existsSync()) {
      throw Exception(
        'Cannot wire native HARs: missing hotfix libflutter.so at '
        '${soFile.path}',
      );
    }
    final soBytes = soFile.readAsBytesSync();
    if (!_bytesContainAscii(soBytes, 'DartHotfix_PrepareEx')) {
      throw Exception(
        'Installed libflutter.so lacks DartHotfix_PrepareEx — refusing to '
        'wire into native HARs (${soFile.path})',
      );
    }
    if (!cacheDir.existsSync()) {
      logger.warn(
        'No ohos-arm64-release engine dir at ${cacheDir.path}; '
        'skip HAR wiring.',
      );
      return;
    }

    final harName = RegExp(
      r'^(arm64_v8a|armeabi_v7a|x86_64)_(release|profile|debug)\.har$',
    );
    final hars = cacheDir
        .listSync(followLinks: false)
        .whereType<File>()
        .where((f) => harName.hasMatch(p.basename(f.path)))
        .toList();
    if (hars.isEmpty) {
      logger.warn(
        'No arm64_v8a_*.har under ${cacheDir.path}; '
        '`flutter build app` may package a community engine.',
      );
      return;
    }

    for (final har in hars) {
      final outcome = _injectLibflutterIntoHar(harFile: har, soFile: soFile);
      switch (outcome) {
        case _HarInjectOutcome.replaced:
          logger.info(
            'Wired hotfix libflutter.so → ${p.basename(har.path)}',
          );
        case _HarInjectOutcome.alreadyCurrent:
          logger.detail(
            '${p.basename(har.path)} already contains hotfix libflutter.so',
          );
        case _HarInjectOutcome.noLibflutterMember:
          throw Exception(
            'Native HAR missing libflutter.so member: ${har.path}',
          );
      }
    }
    assertGenSnapshotMatchesLibflutter(flutterRoot);
  }

  /// Ensures `darwin-x64/gen_snapshot` shares a Product snapshot hash with
  /// hotfix `libflutter.so`. CDN zips have shipped community gen_snapshot
  /// next to hotfix so → runtime `Wrong full snapshot version`.
  void assertGenSnapshotMatchesLibflutter(Directory flutterRoot) {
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
    final soFile = File(p.join(cacheDir.path, 'libflutter.so'));
    final gsFile = File(
      p.join(cacheDir.path, 'darwin-x64', 'gen_snapshot'),
    );
    if (!soFile.existsSync() || !gsFile.existsSync()) {
      logger.warn(
        'Skip snapshot toolchain check '
        '(missing libflutter.so or darwin-x64/gen_snapshot)',
      );
      return;
    }
    final result = Process.runSync('python3', [
      '-c',
      r'''
import re, sys
from pathlib import Path

def hashes(path: Path):
    data = path.read_bytes()
    return set(
        m.group(0).decode()
        for m in re.finditer(rb"(?<![0-9a-f])[0-9a-f]{32}(?![0-9a-f])", data)
    )

so, gs = Path(sys.argv[1]), Path(sys.argv[2])
common = hashes(so) & hashes(gs)
if not common:
    raise SystemExit(
        "gen_snapshot Product snapshot hash does not overlap libflutter.so — "
        "Wrong full snapshot at runtime. Re-pack with "
        "ab_dyn/clang_arm64/gen_snapshot (not community darwin-x64/gen_snapshot)."
    )
preferred = "6c251e9b677e69a315c9feecc708a3ba"
print(preferred if preferred in common else sorted(common)[0])
''',
      soFile.path,
      gsFile.path,
    ]);
    if (result.exitCode != 0) {
      stderr.write(result.stderr);
      throw Exception(
        'OHOS engine snapshot toolchain mismatch '
        '(libflutter.so vs darwin-x64/gen_snapshot).\n'
        '${(result.stderr as String).trim()}',
      );
    }
    final snap = (result.stdout as String).trim();
    if (snap.isNotEmpty) {
      logger.info('Snapshot toolchain OK ($snap)');
    }
  }

  /// Stub AutoFill(API26) types in embedding when the host SDK is older.
  ///
  /// Flutter-OH embedding references `autoFillManager.AutoFillType` /
  /// `ViewData` / `requestAutoFill` (API 26). Hosts compiling with API ≤24
  /// fail ArkTS. Counter / hotfix demos do not need autofill — rewrite
  /// `OhosAutoFillHelper.ets` (in `flutter_embedding_*.har` and any extracted
  /// `oh_modules`) to early-return stubs via
  /// `tool/ohos_hotfix/scripts/patch_autofill_host_sdk.py`.
  void patchAutofillForHostSdk({
    required Directory flutterRoot,
    Directory? projectOhosDir,
  }) {
    final script = _resolveAutofillPatchScript();
    if (script == null) {
      logger.warn(
        'patch_autofill_host_sdk.py not found; '
        'ArkTS may fail on hosts without AutoFill(API26).',
      );
      return;
    }
    final args = <String>[
      script.path,
      flutterRoot.path,
      if (projectOhosDir != null) projectOhosDir.path,
    ];
    final result = Process.runSync('python3', args);
    final out = (result.stdout as String).trim();
    if (out.isNotEmpty) {
      for (final line in out.split('\n')) {
        if (line.startsWith('patched ') || line.startsWith('WARN:')) {
          logger.info(line);
        } else {
          logger.detail(line);
        }
      }
    }
    if (result.exitCode != 0) {
      stderr.write(result.stderr);
      throw Exception(
        'Failed to patch OhosAutoFillHelper for host SDK '
        '(rc=${result.exitCode})',
      );
    }
  }

  /// Make Flutter Module hosts honor `--build-name` / `--build-number`.
  ///
  /// Stock `flutter-hvigor-plugin` only injects `flutter.versionName/Code`
  /// for Flutter *app* projects. Module `.ohos` builds otherwise keep
  /// `AppScope/app.json5` defaults (`1.0.0` / `1000000`).
  void patchModuleVersionInject({
    required Directory flutterRoot,
    Directory? projectRoot,
  }) {
    final script = _resolveModuleVersionInjectScript();
    if (script == null) {
      logger.warn(
        'patch_module_version_inject.py not found; '
        'Flutter Module releases may ignore --build-name/--build-number.',
      );
      return;
    }
    final args = <String>[
      script.path,
      flutterRoot.path,
      if (projectRoot != null) projectRoot.path,
    ];
    final result = Process.runSync('python3', args);
    final out = (result.stdout as String).trim();
    if (out.isNotEmpty) {
      for (final line in out.split('\n')) {
        if (line.startsWith('patched ') ||
            line.startsWith('already ') ||
            line.startsWith('WARN:') ||
            line.startsWith('module_version_inject:')) {
          logger.info(line);
        } else {
          logger.detail(line);
        }
      }
    }
    if (result.exitCode != 0) {
      stderr.write(result.stderr);
      throw Exception(
        'Failed to patch flutter-hvigor-plugin Module version inject '
        '(rc=${result.exitCode})',
      );
    }
  }

  static File? _resolveAutofillPatchScript() {
    final toolRoot = OhosHotfixPipeline.resolveToolRoot();
    if (toolRoot != null) {
      final file = File(
        p.join(toolRoot.path, 'scripts', 'patch_autofill_host_sdk.py'),
      );
      if (file.existsSync()) return file;
    }
    return null;
  }

  static File? _resolveModuleVersionInjectScript() {
    final toolRoot = OhosHotfixPipeline.resolveToolRoot();
    if (toolRoot != null) {
      final file = File(
        p.join(toolRoot.path, 'scripts', 'patch_module_version_inject.py'),
      );
      if (file.existsSync()) return file;
    }
    return null;
  }

  /// Rewrite one gzip+tar HAR so every `libflutter.so` member matches [soFile].
  ///
  /// Drops AppleDouble `._libflutter.so` companions (macOS tar artifacts) so
  /// ohpm cannot pick a stale payload.
  static _HarInjectOutcome _injectLibflutterIntoHar({
    required File harFile,
    required File soFile,
  }) {
    final result = Process.runSync('python3', [
      '-c',
      r'''
import gzip, io, os, sys, tarfile
from pathlib import Path

har_path = Path(sys.argv[1])
so_path = Path(sys.argv[2])
so = so_path.read_bytes()
raw = gzip.decompress(har_path.read_bytes())

replaced = 0
already = True
out = io.BytesIO()
with tarfile.open(fileobj=io.BytesIO(raw), mode="r:") as tin, tarfile.open(
    fileobj=out, mode="w"
) as tout:
    for member in tin.getmembers():
        base = Path(member.name).name
        if base.startswith("._") and base.endswith("libflutter.so"):
            # Drop AppleDouble sidecar.
            continue
        if base == "libflutter.so":
            existing = tin.extractfile(member)
            data = existing.read() if existing is not None else b""
            if data != so:
                already = False
            info = tarfile.TarInfo(name=member.name)
            info.size = len(so)
            info.mode = member.mode
            info.mtime = member.mtime or 0
            info.uid = member.uid
            info.gid = member.gid
            tout.addfile(info, io.BytesIO(so))
            replaced += 1
            continue
        fileobj = tin.extractfile(member)
        tout.addfile(member, fileobj if fileobj is not None else io.BytesIO())

if replaced == 0:
    print("no_libflutter")
    sys.exit(2)
if already:
    print("already")
    sys.exit(0)

tmp = har_path.with_suffix(har_path.suffix + ".tmp")
tmp.write_bytes(gzip.compress(out.getvalue(), compresslevel=9))
os.replace(tmp, har_path)
print("replaced")
''',
      harFile.path,
      soFile.path,
    ]);
    final status = (result.stdout as String).trim();
    if (result.exitCode == 0 && status == 'already') {
      return _HarInjectOutcome.alreadyCurrent;
    }
    if (result.exitCode == 0 && status == 'replaced') {
      return _HarInjectOutcome.replaced;
    }
    if (result.exitCode == 2 || status == 'no_libflutter') {
      return _HarInjectOutcome.noLibflutterMember;
    }
    stderr.write(result.stderr);
    throw Exception(
      'Failed to inject libflutter.so into ${harFile.path} '
      '(rc=${result.exitCode}, status=$status)',
    );
  }

  static bool _bytesContainAscii(List<int> haystack, String needle) {
    final n = ascii.encode(needle);
    if (n.isEmpty || haystack.length < n.length) return false;
    outer:
    for (var i = 0; i <= haystack.length - n.length; i++) {
      for (var j = 0; j < n.length; j++) {
        if (haystack[i + j] != n[j]) continue outer;
      }
      return true;
    }
    return false;
  }

  /// Copy installed libflutter into flutterpatch engine_delivery for builds.
  ///
  /// [workspace] is typically `build/ohos/flutterpatch` under the app project.
  /// Layout: `{workspace}/engine_delivery/<rev>/libflutter.so` + `LATEST`.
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
    final deliveryRoot = Directory(p.join(workspace.path, 'engine_delivery'));
    final destDir = Directory(p.join(deliveryRoot.path, engineRev))
      ..createSync(recursive: true);
    final dest = File(p.join(destDir.path, 'libflutter.so'));
    src.copySync(dest.path);
    File(p.join(deliveryRoot.path, 'LATEST'))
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

  /// Hotfix engine revision installed under the OHOS artifact cache.
  ///
  /// Prefer `.engine_rev` (written by [installEngine]). Fall back to the pin
  /// json, then to a legacy overwrite of `engine.ohos.version` so already-
  /// broken installs still detect the installed rev and can be repaired.
  static String? _readInstalledHotfixEngineRev(Directory flutterRoot) {
    final cacheDir = p.join(
      flutterRoot.path,
      'bin',
      'cache',
      'artifacts',
      'engine',
      'ohos-arm64-release',
    );
    final revFile = File(p.join(cacheDir, '.engine_rev'));
    if (revFile.existsSync()) {
      final value = revFile.readAsStringSync().trim();
      if (value.isNotEmpty) return value;
    }

    final pinFile = File(p.join(cacheDir, 'flutterpatch_ohos_pin.json'));
    if (pinFile.existsSync()) {
      try {
        final decoded = jsonDecode(pinFile.readAsStringSync());
        if (decoded is Map && decoded['engineRev'] is String) {
          final value = (decoded['engineRev'] as String).trim();
          if (value.isNotEmpty) return value;
        }
      } on Object {
        // Ignore corrupt pin sidecar; fall through.
      }
    }

    final legacy = File(
      p.join(flutterRoot.path, 'bin', 'internal', 'engine.ohos.version'),
    );
    if (!legacy.existsSync()) return null;
    final value = legacy.readAsStringSync().trim();
    return value.isEmpty ? null : value;
  }

  /// Restores CPF `bin/internal/engine.ohos.version` when a previous
  /// flutterpatch install overwrote it with the hotfix engine hash.
  ///
  /// Flutter-OH's `update_dart_sdk.sh` keys host Dart SDK downloads off
  /// `engine.ohos.stamp` (copied from this file). Hotfix zips only ship
  /// `ohos-arm64-release` artifacts — not `dart-sdk-*-*.zip` on Huawei OBS.
  Future<void> restoreCommunityEngineOhosVersion(Directory flutterRoot) async {
    final versionFile = File(
      p.join(flutterRoot.path, 'bin', 'internal', 'engine.ohos.version'),
    );
    final hotfixRev = _readInstalledHotfixEngineRev(flutterRoot);
    final current = versionFile.existsSync()
        ? versionFile.readAsStringSync().trim()
        : '';

    String? community;
    final gitShow = await process.run(
      'git',
      [
        '-C',
        flutterRoot.path,
        'show',
        'HEAD:bin/internal/engine.ohos.version',
      ],
      useVendedFlutter: false,
    );
    if (gitShow.exitCode == 0) {
      community = gitShow.stdout.toString().trim();
      if (community.isEmpty) community = null;
    }

    // Restore only when this file was overwritten with the installed hotfix
    // hash. Leave unrelated local edits alone.
    final hijacked = community != null &&
        community.isNotEmpty &&
        hotfixRev != null &&
        current == hotfixRev &&
        current != community;

    if (!hijacked) {
      if (community != null &&
          community.isNotEmpty &&
          current == community &&
          hotfixRev != null) {
        _clearStaleHotfixOhosStamps(
          flutterRoot: flutterRoot,
          hotfixRev: hotfixRev,
        );
      }
      return;
    }

    final restoredCommunity = community!;
    final installedHotfix = hotfixRev!;

    // Persist hotfix rev under the artifact tree before restoring the
    // community version file (legacy installs only had engine.ohos.version).
    final revFile = File(
      p.join(
        flutterRoot.path,
        'bin',
        'cache',
        'artifacts',
        'engine',
        'ohos-arm64-release',
        '.engine_rev',
      ),
    );
    revFile.parent.createSync(recursive: true);
    if (!revFile.existsSync() || revFile.readAsStringSync().trim().isEmpty) {
      revFile.writeAsStringSync('$installedHotfix\n', flush: true);
    }

    versionFile.parent.createSync(recursive: true);
    versionFile.writeAsStringSync('$restoredCommunity\n', flush: true);
    _clearStaleHotfixOhosStamps(
      flutterRoot: flutterRoot,
      hotfixRev: installedHotfix,
    );
    logger.info(
      'Restored community engine.ohos.version ($restoredCommunity); '
      'hotfix engine tracked in '
      'bin/cache/artifacts/engine/ohos-arm64-release/.engine_rev',
    );
  }

  static void _clearStaleHotfixOhosStamps({
    required Directory flutterRoot,
    required String hotfixRev,
  }) {
    final cache = p.join(flutterRoot.path, 'bin', 'cache');
    for (final name in ['engine.ohos.stamp', 'engine-dart-sdk.stamp']) {
      final stampFile = File(p.join(cache, name));
      if (!stampFile.existsSync()) continue;
      if (stampFile.readAsStringSync().trim() == hotfixRev) {
        stampFile.deleteSync();
      }
    }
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

  /// Locates `libflutter.so` + optional host `gen_snapshot` under a local path.
  Future<_LocalEngineArtifacts> _resolveLocalEngineArtifacts({
    required String localEnginePath,
    String? genSnapshotPath,
  }) async {
    var rootPath = localEnginePath.trim();
    if (rootPath.isEmpty) {
      throw Exception('--local-engine path is empty');
    }
    rootPath = p.normalize(p.absolute(rootPath));

    Directory? cleanupDir;
    if (rootPath.toLowerCase().endsWith('.zip')) {
      final zip = File(rootPath);
      if (!zip.existsSync()) {
        throw Exception('Local engine zip not found: $rootPath');
      }
      cleanupDir = Directory.systemTemp.createTempSync(
        'flutterpatch_local_engine_',
      );
      await artifactManager.extractZip(
        zipFile: zip,
        outputDirectory: cleanupDir,
      );
      rootPath = _resolveEngineSource(cleanupDir).path;
    }

    final asFile = File(rootPath);
    late final File libflutter;
    late final Directory searchRoot;
    if (asFile.existsSync() && p.basename(rootPath) == 'libflutter.so') {
      libflutter = asFile;
      searchRoot = asFile.parent;
    } else if (Directory(rootPath).existsSync()) {
      final asDir = Directory(rootPath);
      final direct = File(p.join(asDir.path, 'libflutter.so'));
      if (direct.existsSync()) {
        libflutter = direct;
        searchRoot = asDir;
      } else {
        final nested = File(
          p.join(asDir.path, 'ohos-arm64-release', 'libflutter.so'),
        );
        if (!nested.existsSync()) {
          throw Exception(
            'Local engine path has no libflutter.so: $rootPath\n'
            'Point --local-engine at out/ab_dyn, an ohos-arm64-release dir, '
            'libflutter.so, or ohos-arm64-release.zip.',
          );
        }
        libflutter = nested;
        searchRoot = nested.parent;
      }
    } else {
      throw Exception('Local engine path not found: $rootPath');
    }

    File? genSnapshot;
    final gsOverride = genSnapshotPath?.trim();
    if (gsOverride != null && gsOverride.isNotEmpty) {
      final gs = File(p.normalize(p.absolute(gsOverride)));
      if (!gs.existsSync()) {
        throw Exception('Local gen_snapshot not found: ${gs.path}');
      }
      genSnapshot = gs;
    } else {
      final candidates = <String>[
        // ninja out/ab_dyn host tool (matches hotfix so snapshot hash)
        p.join(searchRoot.path, 'clang_arm64', 'gen_snapshot'),
        p.join(searchRoot.path, 'darwin-x64', 'gen_snapshot'),
        // when --local-engine points at libflutter.so under ab_dyn/
        p.join(searchRoot.parent.path, 'clang_arm64', 'gen_snapshot'),
      ];
      for (final candidate in candidates) {
        final f = File(candidate);
        if (f.existsSync()) {
          genSnapshot = f;
          break;
        }
      }
    }

    return _LocalEngineArtifacts(
      libflutter: libflutter,
      genSnapshot: genSnapshot,
      searchRoot: searchRoot,
      cleanupDir: cleanupDir,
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

/// Resolved files for [OhosFlutter.installLocalEngine].
class _LocalEngineArtifacts {
  _LocalEngineArtifacts({
    required this.libflutter,
    required this.genSnapshot,
    required this.searchRoot,
    this.cleanupDir,
  });

  final File libflutter;
  final File? genSnapshot;
  final Directory searchRoot;
  final Directory? cleanupDir;

  File? companionFile(String name) {
    final direct = File(p.join(searchRoot.path, name));
    if (direct.existsSync()) return direct;
    return null;
  }

  void cleanup() {
    final dir = cleanupDir;
    if (dir != null && dir.existsSync()) {
      dir.deleteSync(recursive: true);
    }
  }
}

/// Result of injecting hotfix `libflutter.so` into one native HAR.
enum _HarInjectOutcome {
  /// HAR rewritten with hotfix so.
  replaced,

  /// HAR already matched hotfix so bytes.
  alreadyCurrent,

  /// HAR had no `libflutter.so` member.
  noLibflutterMember,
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
