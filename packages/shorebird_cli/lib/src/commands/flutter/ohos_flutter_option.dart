import 'package:shorebird_cli/src/shorebird_command.dart';

/// Shared `--ohos` flag for `flutterpatch flutter *` commands.
mixin OhosFlutterOption on ShorebirdCommand {
  /// Registers the non-negatable `--ohos` flag.
  void addOhosOption() {
    argParser.addFlag(
      'ohos',
      help:
          'Target HarmonyOS Flutter-OH SDK / hotfix engine '
          '(instead of Shorebird Flutter for Android/iOS).',
      negatable: false,
    );
  }

  /// Whether `--ohos` was passed.
  bool get isOhos => results['ohos'] == true;
}
