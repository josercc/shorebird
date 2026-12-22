import 'dart:io';

import 'package:mason_logger/mason_logger.dart';
import 'package:shorebird_cli/src/commands/flutter/flutter_revision_arg.dart';
import 'package:shorebird_cli/src/commands/flutter/ohos_flutter_option.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/ohos/ohos_flutter.dart';
import 'package:shorebird_cli/src/shorebird_cli_command_runner.dart';
import 'package:shorebird_cli/src/shorebird_command.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';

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
            'Defaults to FLUTTER_ROOT, last `flutter use --ohos`, or cache.',
      )
      ..addOption(
        'engine-rev',
        help:
            'Pin to a specific ohos-engine/<rev> zip (overrides thin-repo '
            'engineRev).',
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
      'Sync the local OHOS hotfix engine with the published CDN pin. '
      'Requires --ohos.';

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

    final versionArg = versionArgument ??
        shorebirdEnv.getShorebirdYaml()?.ohos?['flutter_version']?.toString() ??
        ohosFlutter.currentVersion ??
        '3.41.9';
    final flutterRootArg = results['flutter-root'] as String?;
    final engineRev = results['engine-rev'] as String?;
    final force = results['force'] == true;

    Directory? workspace;
    try {
      final root = shorebirdEnv.getShorebirdProjectRoot();
      if (root != null) {
        // Best-effort: mirror into hotfix workspace when configured.
        final ohos = shorebirdEnv.getShorebirdYaml()?.ohos;
        final ws = ohos?['workspace']?.toString() ??
            Platform.environment['FLUTTERPATCH_OHOS_WORKSPACE'];
        if (ws != null && ws.trim().isNotEmpty) {
          workspace = Directory(ws.trim());
        }
      }
    } on Object {
      // ignore
    }

    try {
      final result = await ohosFlutter.ensureEngineUpToDate(
        versionArg: versionArg,
        flutterRootArg: flutterRootArg,
        engineRevOverride: engineRev,
        workspace: (workspace != null && workspace.existsSync())
            ? workspace
            : null,
        force: force,
      );
      logger.info(
        'OHOS engine sync: ${result.status.name}'
        '${result.pin != null ? ' → ${result.pin!.engineRev}' : ''}',
      );
      return ExitCode.success.code;
    } on Exception catch (error) {
      logger.err('$error');
      return ExitCode.software.code;
    }
  }
}
