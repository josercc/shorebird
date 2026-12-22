import 'dart:async';

import 'package:mason_logger/mason_logger.dart';
import 'package:shorebird_cli/src/json_output.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/ohos/ohos_flutter.dart';
import 'package:shorebird_cli/src/shorebird_command.dart';
import 'package:shorebird_cli/src/shorebird_process.dart';

/// {@template flutter_config_command}
/// `flutterpatch flutter config`
/// Manage your FlutterPatch Flutter Config.
///
/// Pass `--ohos` to proxy to the selected HarmonyOS Flutter-OH SDK.
/// {@endtemplate}
class FlutterConfigCommand extends ShorebirdProxyCommand {
  @override
  String get description =>
      '''Configure Flutter settings. This proxies to the underlying `flutter config` command. Add --ohos to target HarmonyOS Flutter-OH.''';

  @override
  String get name => 'config';

  @override
  FutureOr<int> run() async {
    final forwarded = List<String>.from(results.rest);
    final isOhos = forwarded.remove('--ohos');

    if (!isOhos) {
      return process.stream('flutter', ['config', ...forwarded]);
    }

    final root = ohosFlutter.currentFlutterRoot;
    if (root == null) {
      const message =
          'No OHOS Flutter SDK selected. '
          'Run `flutterpatch flutter use <version> --ohos` first.';
      if (isJsonMode) {
        emitJsonError(code: JsonErrorCode.usageError, message: message);
      } else {
        logger.err(message);
      }
      return ExitCode.usage.code;
    }

    final flutterBin = ohosFlutter.flutterBinaryFor(root);
    if (!flutterBin.existsSync()) {
      final message = 'OHOS flutter binary missing: ${flutterBin.path}';
      if (isJsonMode) {
        emitJsonError(code: JsonErrorCode.softwareError, message: message);
      } else {
        logger.err(message);
      }
      return ExitCode.software.code;
    }

    return process.stream(flutterBin.path, ['config', ...forwarded]);
  }
}
