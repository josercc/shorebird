import 'dart:io';

import 'package:args/args.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/ohos/ohos_build.dart';
import 'package:shorebird_cli/src/ohos/ohos_flutter.dart';
import 'package:shorebird_cli/src/third_party/flutter_tools/lib/flutter_tools.dart';
import 'package:shorebird_cli/src/toolchain/flutterpatch_rc.dart';

/// Runs OHOS engine sync before release/patch builds.
///
/// Pin resolution (FVM-style): env → project `.flutterpatchrc` → global
/// `ohos_flutter.version` → deprecated `shorebird.yaml` ohos.flutter_version →
/// bundled default.
///
/// When `--local-engine` / `FLUTTERPATCH_LOCAL_ENGINE` is set, overlays that
/// ninja/out build onto the SDK cache (skips CDN) for fast hotfix testing.
Future<void> ensureOhosEngineCurrentForProject({
  required Directory projectRoot,
  required ArgResults argResults,
}) async {
  final skip = _flag(argResults, 'skip-engine-update');
  final force = _flag(argResults, 'force-engine-update');
  final localEngine = _option(argResults, 'local-engine') ??
      Platform.environment['FLUTTERPATCH_LOCAL_ENGINE']?.trim();
  final localGenSnapshot = _option(argResults, 'local-gen-snapshot') ??
      Platform.environment['FLUTTERPATCH_LOCAL_GEN_SNAPSHOT']?.trim();

  // Resolve validates project layout / bundleName; also used for engine mirror
  // under build/ohos/flutterpatch/engine_delivery.
  final cfg = OhosBuildConfig.resolve(projectRoot: projectRoot);
  final resolver = OhosFlutterPinResolver();
  final resolved = resolver.resolve(cwd: projectRoot);
  final versionArg = resolved.version ??
      ohosFlutter.currentVersion ??
      OhosFlutter.bundledPins.first.pinId;
  final engineRev = resolver.resolveEngineRevision(cwd: projectRoot);
  // Prefer explicit FLUTTER_ROOT; otherwise let OhosFlutter.resolveFlutterRoot
  // use global ohos_flutter.root / cache (never shorebird.yaml flutter_root).
  final flutterRootArg = resolver.resolveFlutterRootArg();

  if (resolved.source == 'shorebird.yaml(deprecated)') {
    logger.warn(
      'ohos.flutter_version in shorebird.yaml is deprecated. '
      'Pin with `flutterpatch flutter use $versionArg --ohos` '
      '(.flutterpatchrc) instead.',
    );
  }

  if (localEngine != null &&
      localEngine.isNotEmpty &&
      skip) {
    logger.warn(
      '--local-engine ignores --skip-engine-update '
      '(local overlay still applied).',
    );
  }

  try {
    final result = await ohosFlutter.ensureEngineUpToDate(
      versionArg: versionArg,
      flutterRootArg: flutterRootArg,
      engineRevOverride: engineRev,
      localEnginePath: localEngine,
      localGenSnapshotPath: localGenSnapshot,
      workspace: cfg.flutterpatchOutDir,
      // Local overlay always runs; skip only applies to CDN sync.
      skip: skip && (localEngine == null || localEngine.isEmpty),
      force: force,
    );
    switch (result.status) {
      case OhosEngineSyncStatus.skipped:
        break;
      case OhosEngineSyncStatus.upToDate:
        logger.detail(
          'ohos engine gate: up to date '
          '(pin=$versionArg via ${resolved.source})',
        );
      case OhosEngineSyncStatus.updated:
        logger.info(
          'OHOS engine synced → ${result.pin?.engineRev ?? "(unknown)"}',
        );
    }
  } on Exception catch (error) {
    logger.err('OHOS engine sync failed: $error');
    throw ProcessExit(ExitCode.software.code);
  }
}

bool _flag(ArgResults results, String name) {
  if (!results.options.contains(name)) return false;
  return results[name] == true;
}

String? _option(ArgResults results, String name) {
  if (!results.options.contains(name)) return null;
  final value = results[name] as String?;
  final trimmed = value?.trim();
  return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
}
