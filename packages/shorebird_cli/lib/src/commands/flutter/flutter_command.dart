import 'package:shorebird_cli/src/commands/commands.dart';
import 'package:shorebird_cli/src/shorebird_command.dart';

/// {@template flutter_command}
/// `flutterpatch flutter`
/// Manage your FlutterPatch Flutter installation.
/// {@endtemplate}
class FlutterCommand extends ShorebirdCommand {
  /// {@macro flutter_command}
  FlutterCommand() {
    addSubcommand(FlutterVersionsCommand());
    addSubcommand(FlutterConfigCommand());
    addSubcommand(FlutterInstallCommand());
    addSubcommand(FlutterUseCommand());
    addSubcommand(FlutterGlobalCommand());
    addSubcommand(FlutterSyncCommand());
  }

  @override
  String get description => 'Manage your FlutterPatch Flutter installation.';

  @override
  String get name => 'flutter';
}
