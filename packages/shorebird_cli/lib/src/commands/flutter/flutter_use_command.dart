import 'package:mason_logger/mason_logger.dart';
import 'package:shorebird_cli/src/commands/flutter/flutter_revision_arg.dart';
import 'package:shorebird_cli/src/commands/flutter/ohos_flutter_option.dart';
import 'package:shorebird_cli/src/json_output.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/ohos/ohos_flutter.dart';
import 'package:shorebird_cli/src/shorebird_cli_command_runner.dart';
import 'package:shorebird_cli/src/shorebird_command.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_flutter.dart';

/// {@template flutter_use_command}
/// `flutterpatch flutter use <version>`
/// Install (if needed) and set a Shorebird Flutter SDK revision as the default.
///
/// With `--ohos`, sets the default HarmonyOS Flutter-OH SDK (separate from the
/// Android/iOS Shorebird Flutter pin).
/// {@endtemplate}
class FlutterUseCommand extends ShorebirdCommand
    with FlutterRevisionArg, OhosFlutterOption {
  /// {@macro flutter_use_command}
  FlutterUseCommand() {
    addOhosOption();
    argParser
      ..addOption(
        'flutter-root',
        help:
            'HarmonyOS Flutter-OH SDK root (only with --ohos). '
            'Defaults to FLUTTER_ROOT or flutterpatch cache.',
      )
      ..addFlag(
        'force',
        abbr: 'f',
        help: 'Reinstall the OHOS hotfix engine even if already present.',
        negatable: false,
      );
  }

  @override
  String get description =>
      'Set the default Flutter SDK version (installs it if missing). '
      'Add --ohos for HarmonyOS Flutter-OH.';

  @override
  String get name => 'use';

  @override
  String get invocation =>
      '${runner?.executableName ?? executableName} flutter use <version> '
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

    try {
      final result = await ohosFlutter.install(
        versionArg: versionArg,
        flutterRootArg: flutterRootArg,
        force: force,
      );
      ohosFlutter.use(
        version: result.pin.displayVersion,
        flutterRoot: result.flutterRoot,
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
${lightGreen.wrap('Now using OHOS Flutter ${result.pin.displayVersion}')}
Engine: ${lightCyan.wrap(result.pin.engineRev)}
Path:   ${result.flutterRoot.path}
''',
      );
      return ExitCode.success.code;
    } on Exception catch (error) {
      final message = 'Failed to use OHOS Flutter $versionArg: $error';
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

    try {
      shorebirdEnv.setFlutterRevision(revision);
    } on Exception catch (error) {
      final message = 'Failed to set default Flutter version: $error';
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
        'path': shorebirdEnv.flutterDirectory.path,
      });
      return ExitCode.success.code;
    }

    logger.info(
      '''
${lightGreen.wrap('Now using Flutter $versionLabel')}
Revision: ${lightCyan.wrap(revision)}
''',
    );
    return ExitCode.success.code;
  }
}
