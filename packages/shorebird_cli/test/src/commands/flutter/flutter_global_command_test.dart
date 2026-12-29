import 'dart:io';

import 'package:args/args.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:mocktail/mocktail.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/commands/commands.dart';
import 'package:shorebird_cli/src/json_output.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_flutter.dart';
import 'package:test/test.dart';

import '../../mocks.dart';

void main() {
  group(FlutterGlobalCommand, () {
    const version = '3.27.4';
    const revision = 'abc123def456789012345678901234567890abcd';

    late ArgResults argResults;
    late ShorebirdLogger logger;
    late ShorebirdEnv shorebirdEnv;
    late ShorebirdFlutter shorebirdFlutter;
    late FlutterGlobalCommand command;
    late Directory flutterDirectory;
    late Directory shorebirdRoot;

    R runWithOverrides<R>(R Function() body) {
      return runScoped(
        body,
        values: {
          isJsonModeRef.overrideWith(() => false),
          loggerRef.overrideWith(() => logger),
          shorebirdEnvRef.overrideWith(() => shorebirdEnv),
          shorebirdFlutterRef.overrideWith(() => shorebirdFlutter),
        },
      );
    }

    setUp(() {
      argResults = MockArgResults();
      logger = MockShorebirdLogger();
      shorebirdEnv = MockShorebirdEnv();
      shorebirdFlutter = MockShorebirdFlutter();
      flutterDirectory = Directory.systemTemp.createTempSync();
      shorebirdRoot = Directory.systemTemp.createTempSync('fp_global_');
      command = runWithOverrides(FlutterGlobalCommand.new)
        ..testArgResults = argResults;

      when(() => argResults.rest).thenReturn([version]);
      when(() => argResults['ohos']).thenReturn(false);
      when(() => argResults['force']).thenReturn(false);
      when(() => argResults['flutter-root']).thenReturn(null);
      when(() => shorebirdEnv.flutterDirectory).thenReturn(flutterDirectory);
      when(() => shorebirdEnv.shorebirdRoot).thenReturn(shorebirdRoot);
      when(() => shorebirdEnv.setFlutterRevision(any())).thenAnswer((_) {});
      when(
        () => shorebirdFlutter.ensureDefaultFlutterInstalled(),
      ).thenAnswer((_) async {});
      when(
        () => shorebirdFlutter.fetchRemoteRefs(),
      ).thenAnswer((_) async {});
      when(
        () => shorebirdFlutter.resolveFlutterRevision(version),
      ).thenAnswer((_) async => revision);
      when(
        () => shorebirdFlutter.installRevision(revision: revision),
      ).thenAnswer((_) async {});
      when(
        () => shorebirdFlutter.getVersionForRevision(
          flutterRevision: revision,
        ),
      ).thenAnswer((_) async => version);
    });

    tearDown(() {
      for (final dir in [flutterDirectory, shorebirdRoot]) {
        if (dir.existsSync()) {
          dir.deleteSync(recursive: true);
        }
      }
    });

    test('has correct name and description', () {
      expect(command.name, equals('global'));
      expect(command.description, contains('global'));
      expect(command.description, contains('.flutterpatchrc'));
    });

    test('pins global flutter.version', () async {
      final exitCode = await runWithOverrides(command.run);

      expect(exitCode, equals(ExitCode.success.code));
      verify(() => shorebirdEnv.setFlutterRevision(revision)).called(1);
      verify(
        () => logger.info(any(that: contains('Global Flutter $version'))),
      ).called(1);
    });
  });
}
