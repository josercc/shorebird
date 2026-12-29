import 'dart:io';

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
import 'package:shorebird_cli/src/toolchain/flutterpatch_rc.dart';

/// {@template flutter_use_command}
/// `flutterpatch flutter use <version>`
/// Install (if needed) and pin a Flutter SDK version for the **current
/// project** via `.flutterpatchrc` (FVM-style).
///
/// Machine-wide defaults: `flutterpatch flutter global <version>`.
///
/// With `--ohos`, pins HarmonyOS Flutter-OH for this project.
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
            'Defaults to FLUTTER_ROOT, global ohos pin, or flutterpatch cache.',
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
      'Pin a Flutter SDK version for this project (.flutterpatchrc). '
      'Installs it if missing. Add --ohos for HarmonyOS Flutter-OH. '
      'Use `flutter global` for the machine default.';

  @override
  String get name => 'use';

  @override
  String get invocation =>
      '${runner?.executableName ?? executableName} flutter use <version> '
      '[--ohos]';

  final _rcStore = FlutterpatchRcStore();

  @override
  Future<int> run() async {
    if (isOhos) {
      return _runOhos();
    }
    return _runShorebird();
  }

  Directory? _requireProjectRoot() {
    final root = _rcStore.resolveWritableProjectRoot();
    if (root != null) return root;

    const message =
        'No Flutter/Shorebird project found. '
        'Run this from a directory with pubspec.yaml or shorebird.yaml, '
        'or use `flutterpatch flutter global <version>` for a machine default.';
    if (isJsonMode) {
      emitJsonError(code: JsonErrorCode.usageError, message: message);
    } else {
      logger.err(message);
    }
    return null;
  }

  Future<int> _runOhos() async {
    final versionArg = versionArgument;
    if (versionArg == null) {
      return missingVersionExit(commandName: name);
    }

    final projectRoot = _requireProjectRoot();
    if (projectRoot == null) return ExitCode.usage.code;

    final flutterRootArg = results['flutter-root'] as String?;
    final force = results['force'] == true;

    try {
      final result = await ohosFlutter.install(
        versionArg: versionArg,
        flutterRootArg: flutterRootArg,
        force: force,
      );

      final existing = _rcStore.load(cwd: projectRoot);
      final next = existing.copyWith(
        ohos: (existing.ohos ?? const FlutterpatchRcOhos()).copyWith(
          flutter: result.pin.displayVersion,
        ),
      );
      _rcStore
        ..write(projectRoot: projectRoot, rc: next)
        ..ensureSdkSymlink(
          projectRoot: projectRoot,
          sdkRoot: result.flutterRoot,
          linkName: 'flutter_ohos_sdk',
        );

      final rcPath = p.join(projectRoot.path, flutterpatchRcFileName);

      if (isJsonMode) {
        emitJsonSuccess({
          'scope': 'project',
          'ohos': true,
          'version': result.pin.displayVersion,
          'flutter_version': result.pin.flutterVersion,
          'engine_rev': result.pin.engineRev,
          'path': result.flutterRoot.path,
          'config': rcPath,
        });
        return ExitCode.success.code;
      }

      logger.info(
        '''
${lightGreen.wrap('Project OHOS Flutter ${result.pin.displayVersion}')}
Engine: ${lightCyan.wrap(result.pin.engineRev)}
Path:   ${result.flutterRoot.path}
Pin:    $rcPath

Tip: add .flutterpatch/ to .gitignore (SDK symlink is machine-local).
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

    final projectRoot = _requireProjectRoot();
    if (projectRoot == null) return ExitCode.usage.code;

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

    final flutterPath = p.join(
      shorebirdEnv.shorebirdRoot.path,
      'bin',
      'cache',
      'flutter',
      revision,
    );

    try {
      final existing = _rcStore.load(cwd: projectRoot);
      final next = existing.copyWith(
        flutter: versionLabel,
        flutterRevision: revision,
      );
      _rcStore.write(projectRoot: projectRoot, rc: next);

      final flutterDir = Directory(flutterPath);
      if (flutterDir.existsSync()) {
        _rcStore.ensureSdkSymlink(
          projectRoot: projectRoot,
          sdkRoot: flutterDir,
          linkName: 'flutter_sdk',
        );
      }
    } on Exception catch (error) {
      final message = 'Failed to write project Flutter pin: $error';
      if (isJsonMode) {
        emitJsonError(code: JsonErrorCode.softwareError, message: message);
      } else {
        logger.err(message);
      }
      return ExitCode.software.code;
    }

    final rcPath = p.join(projectRoot.path, flutterpatchRcFileName);

    if (isJsonMode) {
      emitJsonSuccess({
        'scope': 'project',
        'version': versionLabel,
        'revision': revision,
        'path': flutterPath,
        'config': rcPath,
      });
      return ExitCode.success.code;
    }

    logger.info(
      '''
${lightGreen.wrap('Project Flutter $versionLabel')}
Revision: ${lightCyan.wrap(revision)}
Path:     $flutterPath
Pin:      $rcPath

Tip: add .flutterpatch/ to .gitignore (SDK symlink is machine-local).
Machine default: flutterpatch flutter global $versionLabel
''',
    );
    return ExitCode.success.code;
  }
}
