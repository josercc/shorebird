import 'package:mason_logger/mason_logger.dart';
import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/commands/flutter/flutter_revision_arg.dart';
import 'package:shorebird_cli/src/commands/flutter/ohos_flutter_option.dart';
import 'package:shorebird_cli/src/json_output.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/ohos/ohos_flutter.dart';
import 'package:shorebird_cli/src/shorebird_cli_command_runner.dart';
import 'package:shorebird_cli/src/shorebird_command.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_flutter.dart';

/// {@template flutter_global_command}
/// `flutterpatch flutter global <version>`
/// Set the machine-wide default Flutter SDK (when no project `.flutterpatchrc`
/// pin applies).
///
/// With `--ohos`, sets the global HarmonyOS Flutter-OH default.
/// {@endtemplate}
class FlutterGlobalCommand extends ShorebirdCommand
    with FlutterRevisionArg, OhosFlutterOption {
  /// {@macro flutter_global_command}
  FlutterGlobalCommand() {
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
      'Set the global default Flutter SDK for this machine. '
      'Project `.flutterpatchrc` (via `flutter use`) overrides this. '
      'Add --ohos for HarmonyOS Flutter-OH.';

  @override
  String get name => 'global';

  @override
  String get invocation =>
      '${runner?.executableName ?? executableName} flutter global <version> '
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
          'scope': 'global',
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
${lightGreen.wrap('Global OHOS Flutter ${result.pin.displayVersion}')}
Engine: ${lightCyan.wrap(result.pin.engineRev)}
Path:   ${result.flutterRoot.path}

Project override: flutterpatch flutter use ${result.pin.displayVersion} --ohos
''',
      );
      return ExitCode.success.code;
    } on Exception catch (error) {
      final message = 'Failed to set global OHOS Flutter $versionArg: $error';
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
      final message = 'Failed to set global Flutter version: $error';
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
        'scope': 'global',
        'version': versionLabel,
        'revision': revision,
        'path': shorebirdEnv.flutterDirectory.path,
      });
      return ExitCode.success.code;
    }

    logger.info(
      '''
${lightGreen.wrap('Global Flutter $versionLabel')}
Revision: ${lightCyan.wrap(revision)}
Path:     ${p.join(shorebirdEnv.shorebirdRoot.path, 'bin', 'cache', 'flutter', revision)}

Project override: flutterpatch flutter use $versionLabel
''',
    );
    return ExitCode.success.code;
  }
}
