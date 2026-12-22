import 'dart:io';

import 'package:args/args.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/ohos/ohos_build.dart';
import 'package:shorebird_cli/src/ohos/ohos_flutter.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/third_party/flutter_tools/lib/flutter_tools.dart';

/// Runs OHOS engine sync before release/patch builds.
///
/// Reads `shorebird.yaml` `ohos.flutter_version` / `ohos.engine_revision` and
/// compares against CDN + thin-repo pin. Pass `--skip-engine-update` to bypass.
Future<void> ensureOhosEngineCurrentForProject({
  required Directory projectRoot,
  required ArgResults argResults,
}) async {
  final skip = _flag(argResults, 'skip-engine-update');
  final force = _flag(argResults, 'force-engine-update');

  final cfg = OhosBuildConfig.resolve(projectRoot: projectRoot);
  final yaml = shorebirdEnv.getShorebirdYaml();
  final ohos = yaml?.ohos ?? const <String, dynamic>{};

  final versionArg = (ohos['flutter_version'] ??
          ohos['flutterVersion'] ??
          ohosFlutter.currentVersion ??
          '3.41.9')
      .toString();
  final engineRev = (ohos['engine_revision'] ?? ohos['engineRev'])?.toString();
  final flutterRootArg =
      (ohos['flutter_root'] ?? ohos['flutterRoot'])?.toString();

  try {
    final result = await ohosFlutter.ensureEngineUpToDate(
      versionArg: versionArg,
      flutterRootArg: flutterRootArg,
      engineRevOverride: engineRev,
      workspace: cfg.workspace,
      skip: skip,
      force: force,
    );
    switch (result.status) {
      case OhosEngineSyncStatus.skipped:
        break;
      case OhosEngineSyncStatus.upToDate:
        logger.detail('ohos engine gate: up to date');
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
