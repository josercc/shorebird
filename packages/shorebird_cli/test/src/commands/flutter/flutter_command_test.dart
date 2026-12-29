import 'package:shorebird_cli/src/commands/flutter/flutter_command.dart';
import 'package:test/test.dart';

void main() {
  group(FlutterCommand, () {
    test('has correct name and description', () {
      final command = FlutterCommand();
      expect(command.name, equals('flutter'));
      expect(
        command.description,
        equals('Manage your FlutterPatch Flutter installation.'),
      );
    });

    test('registers install, use, and global subcommands', () {
      final command = FlutterCommand();
      expect(
        command.subcommands.keys,
        containsAll(['versions', 'config', 'install', 'use', 'global', 'sync']),
      );
    });
  });
}
