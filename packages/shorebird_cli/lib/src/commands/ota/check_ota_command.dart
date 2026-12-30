import 'dart:io';

import 'package:mason_logger/mason_logger.dart';
import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/cache.dart';
import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/config/config.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/ota/ota.dart';
import 'package:shorebird_cli/src/shorebird_command.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_validator.dart';

/// {@template check_ota_command}
/// `flutterpatch check-ota`
/// Scan Flutter / Android / iOS / OHOS trees and compare against a baseline.
/// {@endtemplate}
class CheckOtaCommand extends ShorebirdCommand {
  /// {@macro check_ota_command}
  CheckOtaCommand() {
    argParser
      ..addOption(
        'flutter',
        help:
            'Flutter project directory (contains pubspec.yaml / lib). '
            'Overrides shorebird.yaml `flutter`. '
            'Default: cwd (or shorebird.yaml `flutter`).',
      )
      ..addOption(
        'app-dir',
        help: 'Same as --flutter (compatibility with other commands).',
      )
      ..addOption(
        'android',
        help:
            'Android project directory (optional). '
            'Overrides shorebird.yaml `android`. '
            'Default: <flutter>/android when present.',
      )
      ..addOption(
        'ios',
        help:
            'iOS project directory (optional). '
            'Overrides shorebird.yaml `ios`. '
            'Default: <flutter>/ios when present.',
      )
      ..addOption(
        'ohos',
        help:
            'HarmonyOS project directory (optional). '
            'Overrides shorebird.yaml `ohos`. '
            'Default: <flutter>/ohos when present.',
      )
      ..addOption(
        'version',
        help:
            'Fetch server snapshot / resource config for this '
            'release_version as baseline.',
      )
      ..addOption(
        'out',
        abbr: 'o',
        help:
            'Snapshot output path '
            '(default: <flutter>/flutterpatch_snapshot.json).',
      )
      ..addOption(
        'unsupported-out',
        help:
            'Write unsupported (native / platform) file changes as JSON '
            'to this path. Written even when the list is empty.',
      )
      ..addOption(
        'supported-out',
        help:
            'Write supported (Dart / Flutter-asset) file changes as JSON '
            'to this path. Written even when the list is empty.',
      )
      ..addOption(
        'resources-out',
        help:
            'Write the hot-update resource config JSON to this path: '
            'full local inventory (`resources`), incremental '
            '(`asset_changes`), and unsupported '
            '(`unsupported_asset_changes`). Written even when empty.',
      )
      ..addOption(
        'baseline',
        help:
            'Local baseline snapshot path '
            '(alternative to --version; default: existing --out).',
      )
      ..addFlag(
        'write',
        defaultsTo: true,
        help: 'Write/update the local snapshot after scanning.',
      )
      ..addFlag(
        'include-dev',
        negatable: false,
        help: 'Also scan direct dev dependency packages.',
      )
      ..addFlag(
        'list-paths',
        negatable: false,
        help:
            'Print paths that would be included in the OTA snapshot '
            '(no write, no compare).',
      )
      ..addOption(
        'platform',
        allowed: ['android', 'ios', 'ohos'],
        help:
            'Scope check to one platform: only scan/compare that platform\'s '
            'native trees, load matching [android]/[ios]/[ohos] ignore '
            'sections, and filter the server baseline. '
            'Without this flag all platforms are checked.',
      )
      ..addFlag(
        'refresh-baseline',
        negatable: false,
        help:
            'Ignore local server-baseline content cache and re-download '
            '(with --version).',
      )
      ..addOption(
        'app-id',
        help: 'App id (default: shorebird.yaml app_id).',
      );
  }

  @override
  String get name => 'check-ota';

  @override
  String get description =>
      'Scan project trees and check whether changes are OTA-patchable.';

  @override
  Future<int> run() async {
    try {
      final yaml = shorebirdEnv.getShorebirdYaml();
      final dirs = resolveProjectDirs(
        flutterCli:
            (results['flutter'] as String?) ?? (results['app-dir'] as String?),
        androidCli: results['android'] as String?,
        iosCli: results['ios'] as String?,
        ohosCli: results['ohos'] as String?,
        yaml: yaml,
      );
      final flutterPath = dirs.flutter;
      final platform = results['platform'] as String?;

      // When scoped to one platform, do not scan the other project trees.
      final androidDir =
          (platform == 'ios' || platform == 'ohos') ? null : dirs.android;
      final iosDir =
          (platform == 'android' || platform == 'ohos') ? null : dirs.ios;
      final ohosDir =
          (platform == 'android' || platform == 'ios') ? null : dirs.ohos;

      if (results['list-paths'] == true) {
        final ignore = FlutterPatchIgnore.load(flutterPath, platform: platform);
        final result = await checkOta(
          flutterDir: flutterPath,
          androidDir: androidDir,
          iosDir: iosDir,
          ohosDir: ohosDir,
          writeSnapshot: false,
          skipLocalBaseline: true,
          includeDev: results['include-dev'] == true,
          ignore: ignore,
          platform: platform,
        );
        printIgnoreNotice(ignore);
        printPaths(
          result.snapshot.files.map((f) => f.path),
          header: '==> OTA snapshot paths (${result.snapshot.files.length})',
        );
        return ExitCode.success.code;
      }

      final versionOpt = (results['version'] as String?)?.trim();
      final version = (versionOpt != null && versionOpt.isNotEmpty)
          ? versionOpt
          : null;

      OtaSnapshot? serverSnapshot;
      var assetChanges = const <Map<String, Object?>>[];
      var unsupportedAssetChanges = const <Map<String, Object?>>[];
      int? snapNumber;
      int? resNumber;
      String? releaseVersion;
      final ignore = FlutterPatchIgnore.load(flutterPath, platform: platform);
      final supported = SupportedResourceExtensions.load(flutterPath);

      // Always scan local assets for the full inventory. Diff against the
      // server resource baseline only when that baseline exists.
      final localAssets = await scanFlutterAssets(
        appDir: flutterPath,
        outPath: null,
        includeDev: results['include-dev'] == true,
        releaseVersion: version,
        ignore: ignore,
        supported: supported,
      );
      final resources = <Map<String, Object?>>[
        for (final r in localAssets.resources)
          Map<String, Object?>.from(r.toJson()),
      ];

      if (version != null) {
        try {
          await shorebirdValidator.validatePreconditions(
            checkUserIsAuthenticated: true,
          );
        } on PreconditionFailedException catch (e) {
          return e.exitCode.code;
        }

        final explicitAppId = (results['app-id'] as String?)?.trim();
        final appId = (explicitAppId != null && explicitAppId.isNotEmpty)
            ? explicitAppId
            : yaml?.appId;
        if (appId == null || appId.isEmpty) {
          logger.err(
            'Missing app_id. Pass --app-id or run from a project with '
            'shorebird.yaml.',
          );
          return ExitCode.software.code;
        }

        logger.info('==> Fetching server baseline: $version (app_id=$appId)');
        final baselineCache = BaselineContentCache(
          Directory(
            p.join(Cache.shorebirdFlutterpatchDirectory.path, 'baselines'),
          ),
        );
        final baseline = await fetchServerBaseline(
          client: codePushClientWrapper.codePushClient,
          appId: appId,
          releaseVersion: version,
          platform: platform,
          cache: baselineCache,
          forceRefresh: results['refresh-baseline'] == true,
        );
        serverSnapshot = baseline.snapshot;
        snapNumber = baseline.snapshotNumber;
        resNumber = baseline.resourceNumber;
        releaseVersion = version;

        if (baseline.resourceAssets.isNotEmpty) {
          final unsupported = FlutterPatchIgnore.loadUnsupported(
            flutterPath,
            platform: platform,
          );
          final classified = diffAndClassifyScannedAssets(
            baseline: baseline.resourceAssets,
            next: localAssets.resources,
            ignore: ignore,
            supported: supported,
            unsupported: unsupported,
          );
          assetChanges = classified.hotChanges;
          unsupportedAssetChanges = classified.unsupportedChanges;
        }

        if (serverSnapshot == null && results['baseline'] == null) {
          logger.info(
            'Note: no server snapshot; falling back to local baseline if any.',
          );
        }
      }

      final result = await checkOta(
        flutterDir: flutterPath,
        androidDir: androidDir,
        iosDir: iosDir,
        ohosDir: ohosDir,
        outPath: results['out'] as String?,
        baselinePath: results['baseline'] as String?,
        baselineSnapshot: serverSnapshot,
        baselineSourceLabel: serverSnapshot != null ? 'server' : null,
        releaseVersion: releaseVersion,
        serverSnapshotNumber: snapNumber,
        serverResourceNumber: resNumber,
        resources: resources,
        assetChanges: assetChanges,
        unsupportedAssetChanges: unsupportedAssetChanges,
        writeSnapshot: results['write'] != false,
        skipLocalBaseline: serverSnapshot != null,
        includeDev: results['include-dev'] == true,
        ignore: ignore,
        platform: platform,
      );

      if (isJsonMode) {
        emitJsonSuccess(result.toJson());
      } else {
        printCheckOtaReport(result);
      }

      final unsupportedOut = (results['unsupported-out'] as String?)?.trim();
      if (unsupportedOut != null && unsupportedOut.isNotEmpty) {
        writeUnsupportedFilesJson(result, unsupportedOut);
        if (!isJsonMode) {
          logger.info(
            'Wrote unsupported files JSON → $unsupportedOut '
            '(${result.blockingChanges.length})',
          );
        }
      }

      final supportedOut = (results['supported-out'] as String?)?.trim();
      if (supportedOut != null && supportedOut.isNotEmpty) {
        writeSupportedFilesJson(result, supportedOut);
        if (!isJsonMode) {
          logger.info(
            'Wrote supported files JSON → $supportedOut '
            '(${result.patchableChanges.length} files, '
            '${result.assetChanges.length} assets)',
          );
        }
      }

      final resourcesOut = (results['resources-out'] as String?)?.trim();
      if (resourcesOut != null && resourcesOut.isNotEmpty) {
        writeResourcesJson(result, resourcesOut);
        if (!isJsonMode) {
          logger.info(
            'Wrote resources JSON → $resourcesOut '
            '(${result.resources.length} resources, '
            '${result.assetChanges.length} changes, '
            '${result.unsupportedAssetChanges.length} unsupported)',
          );
        }
      }

      // 2 = OTA patch not applicable (no baseline / no changes / blocked).
      if (!result.otaSupported) {
        return 2;
      }
      return ExitCode.success.code;
    } on Exception catch (error) {
      logger.err('$error');
      return ExitCode.software.code;
    }
  }
}
