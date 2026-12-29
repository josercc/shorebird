import 'dart:io';

import 'package:mason_logger/mason_logger.dart';
import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/commands/flutter/flutter_revision_arg.dart';
import 'package:shorebird_cli/src/commands/flutter/ohos_flutter_option.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/ohos/ohos_flutter.dart';
import 'package:shorebird_cli/src/shorebird_cli_command_runner.dart';
import 'package:shorebird_cli/src/shorebird_command.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/toolchain/flutterpatch_rc.dart';

/// {@template flutter_sync_command}
/// `flutterpatch flutter sync --ohos [version]`
///
/// Detect whether the local OHOS hotfix engine is behind the published pin /
/// CDN manifest and download if needed.
/// {@endtemplate}
class FlutterSyncCommand extends ShorebirdCommand
    with FlutterRevisionArg, OhosFlutterOption {
  /// {@macro flutter_sync_command}
  FlutterSyncCommand() {
    addOhosOption();
    argParser
      ..addOption(
        'flutter-root',
        help:
            'HarmonyOS Flutter-OH SDK root (only with --ohos). '
            'Defaults to FLUTTER_ROOT, global ohos pin, or cache.',
      )
      ..addOption(
        'engine-rev',
        help:
            'Pin to a specific ohos-engine/<rev> zip (overrides thin-repo '
            'engineRev).',
      )
      ..addOption(
        'local-engine',
        help:
            'Overlay a local engine build (out/ab_dyn, ohos-arm64-release, '
            'libflutter.so, or .zip) onto the Flutter-OH SDK cache instead '
            'of downloading from CDN. Also: FLUTTERPATCH_LOCAL_ENGINE.',
      )
      ..addOption(
        'local-gen-snapshot',
        help:
            'Host gen_snapshot matching --local-engine (default: '
            '<local-engine>/clang_arm64/gen_snapshot). '
            'Also: FLUTTERPATCH_LOCAL_GEN_SNAPSHOT.',
      )
      ..addFlag(
        'force',
        abbr: 'f',
        help: 'Re-download even when local rev already matches.',
        negatable: false,
      );
  }

  @override
  String get description =>
      'Sync the local OHOS hotfix engine with the published CDN pin, '
      'or overlay --local-engine for fast testing. Requires --ohos.';

  @override
  String get name => 'sync';

  @override
  String get invocation =>
      '${runner?.executableName ?? executableName} flutter sync --ohos '
      '[version]';

  @override
  Future<int> run() async {
    if (!isOhos) {
      logger.err('flutter sync currently only supports --ohos');
      return ExitCode.usage.code;
    }

    final pinResolver = OhosFlutterPinResolver();
    final projectRoot = shorebirdEnv.getShorebirdProjectRoot() ??
        shorebirdEnv.getFlutterProjectRoot();
    final resolved = pinResolver.resolve(cwd: projectRoot);
    final versionArg = versionArgument ??
        resolved.version ??
        ohosFlutter.currentVersion ??
        '3.41.9';

    if (versionArgument == null &&
        resolved.source == 'shorebird.yaml(deprecated)') {
      logger.warn(
        'ohos.flutter_version in shorebird.yaml is deprecated. '
        'Pin with `flutterpatch flutter use $versionArg --ohos` instead.',
      );
    }

    final flutterRootArg = results['flutter-root'] as String? ??
        pinResolver.resolveFlutterRootArg();
    final engineRev = results['engine-rev'] as String? ??
        pinResolver.resolveEngineRevision(cwd: projectRoot);
    final force = results['force'] == true;
    final localEngine = _nonEmpty(results['local-engine'] as String?) ??
        _nonEmpty(Platform.environment['FLUTTERPATCH_LOCAL_ENGINE']);
    final localGenSnapshot =
        _nonEmpty(results['local-gen-snapshot'] as String?) ??
            _nonEmpty(Platform.environment['FLUTTERPATCH_LOCAL_GEN_SNAPSHOT']);

    Directory? mirrorDir;
    try {
      final root = shorebirdEnv.getFlutterProjectRoot() ??
          shorebirdEnv.getShorebirdProjectRoot();
      if (root != null) {
        mirrorDir = Directory(
          p.join(root.path, 'build', 'ohos', 'flutterpatch'),
        );
      }
    } on Object {
      // ignore
    }

    try {
      final result = await ohosFlutter.ensureEngineUpToDate(
        versionArg: versionArg,
        flutterRootArg: flutterRootArg,
        engineRevOverride: engineRev,
        localEnginePath: localEngine,
        localGenSnapshotPath: localGenSnapshot,
        workspace: mirrorDir,
        force: force,
      );
      logger.info(
        'OHOS engine sync: ${result.status.name}'
        '${result.pin != null ? ' → ${result.pin!.engineRev}' : ''}'
        ' (pin via ${versionArgument != null ? 'cli' : resolved.source})',
      );
      return ExitCode.success.code;
    } on Exception catch (error) {
      logger.err('$error');
      return ExitCode.software.code;
    }
  }
}

String? _nonEmpty(String? value) {
  final trimmed = value?.trim();
  return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
}
