import 'dart:io';

import 'package:mason_logger/mason_logger.dart';
import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/commands/flutter/flutter_revision_arg.dart';
import 'package:shorebird_cli/src/commands/flutter/ohos_flutter_option.dart';
import 'package:shorebird_cli/src/json_output.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/ohos/ohos_entitlement.dart';
import 'package:shorebird_cli/src/ohos/ohos_flutter.dart';
import 'package:shorebird_cli/src/shorebird_cli_command_runner.dart';
import 'package:shorebird_cli/src/shorebird_command.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_flutter.dart';
import 'package:shorebird_cli/src/third_party/flutter_tools/lib/flutter_tools.dart';

/// {@template flutter_install_command}
/// `flutterpatch flutter install <version>`
/// Install a Shorebird Flutter SDK revision and precache platform resources.
///
/// With `--ohos`, installs the CPF Flutter-OH SDK (if needed) and the hotfix
/// engine zip from `engine.flutterpatch.cn`.
/// {@endtemplate}
class FlutterInstallCommand extends ShorebirdCommand
    with FlutterRevisionArg, OhosFlutterOption {
  /// {@macro flutter_install_command}
  FlutterInstallCommand() {
    addOhosOption();
    argParser
      ..addOption(
        'flutter-root',
        help:
            'HarmonyOS Flutter-OH SDK root (only with --ohos). '
            'Defaults to FLUTTER_ROOT, last `flutter use --ohos`, or '
            'flutterpatch cache.',
      )
      ..addOption(
        'base-url',
        help:
            'FlutterPatch control_api base URL (only with --ohos). '
            'Used to check enterprise+ ohos_hotfix entitlement via token. '
            'Defaults to shorebird.yaml base_url.',
      )
      ..addFlag(
        'force',
        abbr: 'f',
        help: 'Reinstall the OHOS hotfix engine even if already present.',
        negatable: false,
      )
      ..addOption(
        'local-engine',
        help:
            'OHOS only: install from a local engine build instead of CDN '
            '(out/ab_dyn, ohos-arm64-release, libflutter.so, or .zip). '
            'Also: FLUTTERPATCH_LOCAL_ENGINE.',
      )
      ..addOption(
        'local-gen-snapshot',
        help:
            'OHOS only: host gen_snapshot for --local-engine. '
            'Also: FLUTTERPATCH_LOCAL_GEN_SNAPSHOT.',
      );
  }

  @override
  String get description =>
      'Install a Flutter SDK version and its platform resources. '
      'Add --ohos for HarmonyOS Flutter-OH + hotfix engine.';

  @override
  String get name => 'install';

  @override
  String get invocation =>
      '${runner?.executableName ?? executableName} flutter install <version> '
      '[--ohos]';

  @override
  Future<int> run() async {
    if (isOhos) {
      return _runOhos();
    }
    return _runShorebird();
  }

  Future<int> _runOhos() async {
    final versionArg = versionArgument;
    if (versionArg == null) {
      return missingVersionExit(commandName: name);
    }

    final flutterRootArg = results['flutter-root'] as String?;
    final force = results['force'] == true;
    final localEngine = _nonEmpty(results['local-engine'] as String?) ??
        _nonEmpty(Platform.environment['FLUTTERPATCH_LOCAL_ENGINE']);
    final localGenSnapshot =
        _nonEmpty(results['local-gen-snapshot'] as String?) ??
            _nonEmpty(Platform.environment['FLUTTERPATCH_LOCAL_GEN_SNAPSHOT']);
    final baseUrlRaw = (results['base-url'] as String?)?.trim();
    Uri? baseUrlOverride;
    if (baseUrlRaw != null && baseUrlRaw.isNotEmpty) {
      baseUrlOverride = Uri.tryParse(baseUrlRaw);
      if (baseUrlOverride == null ||
          !baseUrlOverride.hasScheme ||
          baseUrlOverride.host.isEmpty) {
        final message = 'Invalid --base-url: $baseUrlRaw';
        if (isJsonMode) {
          emitJsonError(code: JsonErrorCode.usageError, message: message);
        } else {
          logger.err(message);
        }
        return ExitCode.usage.code;
      }
    }

    // Local overlay is a dev path — skip enterprise entitlement / CDN auth.
    final usingLocal =
        localEngine != null && localEngine.isNotEmpty;
    if (!usingLocal) {
      try {
        await ensureOhosHotfixEntitled(baseUrlOverride: baseUrlOverride);
      } on ProcessExit catch (e) {
        if (isJsonMode) {
          emitJsonError(
            code: JsonErrorCode.softwareError,
            message: 'HarmonyOS hotfix requires enterprise license or above',
          );
        }
        return e.exitCode;
      }
    }

    final progress = isJsonMode
        ? null
        : logger.progress(
            usingLocal
                ? 'Installing OHOS Flutter $versionArg (local engine)'
                : 'Installing OHOS Flutter $versionArg',
          );

    try {
      final result = await ohosFlutter.install(
        versionArg: versionArg,
        flutterRootArg: flutterRootArg,
        force: force,
        localEnginePath: localEngine,
        localGenSnapshotPath: localGenSnapshot,
        baseUrlOverride: baseUrlOverride,
      );
      progress?.complete(
        'Installed OHOS ${result.pin.displayVersion} '
        '(engine ${result.pin.engineRev})',
      );

      if (isJsonMode) {
        emitJsonSuccess({
          'ohos': true,
          'version': result.pin.displayVersion,
          'flutter_version': result.pin.flutterVersion,
          'engine_rev': result.pin.engineRev,
          'path': result.flutterRoot.path,
        });
        return ExitCode.success.code;
      }

      logger.info(
        '''
${lightGreen.wrap('Installed OHOS Flutter ${result.pin.displayVersion}')}
Engine: ${lightCyan.wrap(result.pin.engineRev)}
Path:   ${result.flutterRoot.path}

Next:
  flutterpatch flutter use ${result.pin.displayVersion} --ohos
  export FLUTTER_ROOT=${result.flutterRoot.path}
''',
      );
      return ExitCode.success.code;
    } on Exception catch (error) {
      progress?.fail('Install failed');
      final message = 'Failed to install OHOS Flutter $versionArg: $error';
      if (isJsonMode) {
        emitJsonError(code: JsonErrorCode.softwareError, message: message);
      } else {
        logger.err(message);
      }
      return ExitCode.software.code;
    }
  }

  Future<int> _runShorebird() async {
    final versionArg = versionArgument;
    if (versionArg == null) {
      return missingVersionExit(commandName: name);
    }

    final resolved = await resolveRevision(versionArg);
    final revision = resolved.revision;
    if (revision == null) return resolved.exitCode;

    try {
      await shorebirdFlutter.installRevision(revision: revision);
    } on Exception catch (error) {
      final message = 'Failed to install Flutter $versionArg: $error';
      if (isJsonMode) {
        emitJsonError(code: JsonErrorCode.softwareError, message: message);
      } else {
        logger.err(message);
      }
      return ExitCode.software.code;
    }

    final versionLabel =
        await shorebirdFlutter.getVersionForRevision(
          flutterRevision: revision,
        ) ??
        versionArg;

    if (isJsonMode) {
      emitJsonSuccess({
        'version': versionLabel,
        'revision': revision,
        'path': p.join(
          shorebirdEnv.shorebirdRoot.path,
          'bin',
          'cache',
          'flutter',
          revision,
        ),
      });
      return ExitCode.success.code;
    }

    logger.info(
      '''
${lightGreen.wrap('Installed Flutter $versionLabel')}
Revision: ${lightCyan.wrap(revision)}
''',
    );
    return ExitCode.success.code;
  }
}

String? _nonEmpty(String? value) {
  final trimmed = value?.trim();
  return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
}
