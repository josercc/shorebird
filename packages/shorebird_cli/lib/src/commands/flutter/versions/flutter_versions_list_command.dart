import 'dart:io';

import 'package:mason_logger/mason_logger.dart';
import 'package:shorebird_cli/src/commands/flutter/ohos_flutter_option.dart';
import 'package:shorebird_cli/src/json_output.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/ohos/ohos_flutter.dart';
import 'package:shorebird_cli/src/shorebird_command.dart';
import 'package:shorebird_cli/src/shorebird_flutter.dart';

/// {@template flutter_versions_list_command}
/// `flutterpatch flutter versions list`
/// List available Flutter versions.
///
/// With `--ohos`, lists HarmonyOS Flutter-OH pins from the public thin repo.
/// {@endtemplate}
class FlutterVersionsListCommand extends ShorebirdCommand
    with OhosFlutterOption {
  /// {@macro flutter_versions_list_command}
  FlutterVersionsListCommand() {
    addOhosOption();
  }

  @override
  String get description =>
      'List available Flutter versions. '
      'Add --ohos for HarmonyOS Flutter-OH pins.';

  @override
  String get name => 'list';

  @override
  Future<int> run() async {
    if (isOhos) {
      return _runOhos();
    }
    return _runShorebird();
  }

  Future<int> _runOhos() async {
    final progress = isJsonMode
        ? null
        : logger.progress('Fetching OHOS Flutter versions');

    try {
      final pins = await ohosFlutter.listPins();
      progress?.complete();
      final current = ohosFlutter.currentVersion;

      if (isJsonMode) {
        emitJsonSuccess({
          'ohos': true,
          'current_version': current,
          'versions': [
            for (final pin in pins)
              {
                'pin_id': pin.pinId,
                'version': pin.displayVersion,
                'flutter_version': pin.flutterVersion,
                'engine_rev': pin.engineRev,
              },
          ],
        });
        return ExitCode.success.code;
      }

      logger.info('📦 OHOS Flutter Versions');
      if (pins.isEmpty) {
        logger.info('  (none)');
        return ExitCode.success.code;
      }
      for (final pin in pins) {
        final label = pin.displayVersion;
        final mark = label == current || pin.pinId == current;
        final line = mark ? lightCyan.wrap('✓ $label') : '  $label';
        logger.info('$line  (pin ${pin.pinId}, engine ${pin.engineRev})');
      }
      return ExitCode.success.code;
    } on Exception catch (error) {
      if (isJsonMode) {
        emitJsonError(
          code: JsonErrorCode.fetchFailed,
          message: 'Failed to fetch OHOS Flutter versions: $error',
        );
        return ExitCode.software.code;
      }
      progress?.fail('Failed to fetch OHOS Flutter versions.');
      logger.err('$error');
      return ExitCode.software.code;
    }
  }

  Future<int> _runShorebird() async {
    try {
      await shorebirdFlutter.ensureDefaultFlutterInstalled();
    } on Exception catch (error) {
      final message = 'Failed to install the default Flutter SDK: $error';
      if (isJsonMode) {
        emitJsonError(code: JsonErrorCode.softwareError, message: message);
      } else {
        logger.err(message);
      }
      return ExitCode.software.code;
    }

    final progress = isJsonMode
        ? null
        : logger.progress('Fetching Flutter versions');

    String? currentVersion;
    try {
      currentVersion = await shorebirdFlutter.getVersionString();
    } on ProcessException catch (error) {
      logger.detail('Unable to determine Flutter version.\n${error.message}');
    }

    final List<String> versions;
    try {
      versions = await shorebirdFlutter.getVersions();
      progress?.cancel();
    } on Exception catch (error) {
      if (isJsonMode) {
        emitJsonError(
          code: JsonErrorCode.fetchFailed,
          message: 'Failed to fetch Flutter versions: $error',
        );
        return ExitCode.software.code;
      }
      progress?.fail('Failed to fetch Flutter versions.');
      logger.err('$error');
      return ExitCode.software.code;
    }

    if (isJsonMode) {
      emitJsonSuccess({
        'current_version': currentVersion,
        'versions': versions.reversed.toList(),
      });
      return ExitCode.success.code;
    }

    logger.info('📦 Flutter Versions');
    for (final version in versions.reversed) {
      logger.info(
        version == currentVersion ? lightCyan.wrap('✓ $version') : '  $version',
      );
    }
    return ExitCode.success.code;
  }
}
