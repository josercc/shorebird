import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/commands/commands.dart';
import 'package:shorebird_cli/src/json_output.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/ohos/ohos_flutter.dart';
import 'package:shorebird_cli/src/ohos/ohos_flutter_pin.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_flutter.dart';
import 'package:test/test.dart';

import '../../helpers.dart';
import '../../mocks.dart';

void main() {
  group(FlutterInstallCommand, () {
    const version = '3.27.4';
    const revision = 'abc123def456789012345678901234567890abcd';

    late ArgResults argResults;
    late ShorebirdLogger logger;
    late ShorebirdEnv shorebirdEnv;
    late ShorebirdFlutter shorebirdFlutter;
    late OhosFlutter ohosFlutter;
    late FlutterInstallCommand command;
    late Directory shorebirdRoot;
    late Progress progress;

    R runWithOverrides<R>(R Function() body) {
      return runScoped(
        body,
        values: {
          isJsonModeRef.overrideWith(() => false),
          loggerRef.overrideWith(() => logger),
          shorebirdEnvRef.overrideWith(() => shorebirdEnv),
          shorebirdFlutterRef.overrideWith(() => shorebirdFlutter),
          ohosFlutterRef.overrideWith(() => ohosFlutter),
        },
      );
    }

    setUp(() {
      argResults = MockArgResults();
      logger = MockShorebirdLogger();
      progress = MockProgress();
      shorebirdEnv = MockShorebirdEnv();
      shorebirdFlutter = MockShorebirdFlutter();
      ohosFlutter = MockOhosFlutter();
      shorebirdRoot = Directory.systemTemp.createTempSync();
      command = runWithOverrides(FlutterInstallCommand.new)
        ..testArgResults = argResults;

      when(() => logger.progress(any())).thenReturn(progress);

      when(() => argResults.rest).thenReturn([version]);
      when(() => argResults['ohos']).thenReturn(false);
      when(() => argResults['force']).thenReturn(false);
      when(() => argResults['flutter-root']).thenReturn(null);
      when(() => shorebirdEnv.shorebirdRoot).thenReturn(shorebirdRoot);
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
      if (shorebirdRoot.existsSync()) {
        shorebirdRoot.deleteSync(recursive: true);
      }
    });

    test('has correct name and description', () {
      expect(command.name, equals('install'));
      expect(command.description, contains('Install a Flutter SDK version'));
      expect(command.description, contains('--ohos'));
    });

    test('exits with usage when version is missing', () async {
      when(() => argResults.rest).thenReturn([]);

      final exitCode = await runWithOverrides(command.run);

      expect(exitCode, equals(ExitCode.usage.code));
      verify(
        () => logger.err(any(that: contains('Missing required'))),
      ).called(1);
      verifyNever(
        () => shorebirdFlutter.installRevision(
          revision: any(named: 'revision'),
        ),
      );
    });

    test('exits with software when version is not found', () async {
      when(
        () => shorebirdFlutter.resolveFlutterRevision(version),
      ).thenAnswer((_) async => null);

      final exitCode = await runWithOverrides(command.run);

      expect(exitCode, equals(ExitCode.software.code));
      verify(
        () => logger.err(any(that: contains('Version $version not found'))),
      ).called(1);
      verifyNever(
        () => shorebirdFlutter.installRevision(
          revision: any(named: 'revision'),
        ),
      );
    });

    test('exits with software when resolve throws', () async {
      when(
        () => shorebirdFlutter.resolveFlutterRevision(version),
      ).thenThrow(Exception('boom'));

      final exitCode = await runWithOverrides(command.run);

      expect(exitCode, equals(ExitCode.software.code));
      verify(
        () => logger.err(
          any(that: contains('Unable to determine revision')),
        ),
      ).called(1);
    });

    test('exits with software when install fails', () async {
      when(
        () => shorebirdFlutter.installRevision(revision: revision),
      ).thenThrow(Exception('install failed'));

      final exitCode = await runWithOverrides(command.run);

      expect(exitCode, equals(ExitCode.software.code));
      verify(
        () => logger.err(any(that: contains('Failed to install'))),
      ).called(1);
    });

    test('installs revision and exits successfully', () async {
      final exitCode = await runWithOverrides(command.run);

      expect(exitCode, equals(ExitCode.success.code));
      verifyInOrder([
        () => shorebirdFlutter.ensureDefaultFlutterInstalled(),
        () => shorebirdFlutter.fetchRemoteRefs(),
        () => shorebirdFlutter.resolveFlutterRevision(version),
        () => shorebirdFlutter.installRevision(revision: revision),
        () => logger.info(any(that: contains('Installed Flutter $version'))),
      ]);
      verifyNever(() => shorebirdEnv.setFlutterRevision(any()));
    });

    group('when --json is passed', () {
      late List<String> stdoutOutput;

      R runJsonWithOverrides<R>(R Function() body) {
        return runScoped(
          body,
          values: {
            isJsonModeRef.overrideWith(() => true),
            loggerRef.overrideWith(() => logger),
            shorebirdEnvRef.overrideWith(() => shorebirdEnv),
            shorebirdFlutterRef.overrideWith(() => shorebirdFlutter),
            ohosFlutterRef.overrideWith(() => ohosFlutter),
          },
        );
      }

      setUp(() {
        stdoutOutput = [];
        command = runJsonWithOverrides(FlutterInstallCommand.new)
          ..testArgResults = argResults;
      });

      test('emits JSON success', () async {
        final exitCode = await captureStdout(
          () => runJsonWithOverrides(command.run),
          captured: stdoutOutput,
        );

        expect(exitCode, equals(ExitCode.success.code));
        final json = jsonDecode(stdoutOutput.first) as Map<String, dynamic>;
        expect(json['status'], equals('success'));
        final data = json['data'] as Map<String, dynamic>;
        expect(data['version'], equals(version));
        expect(data['revision'], equals(revision));
        expect(
          data['path'],
          equals(
            p.join(shorebirdRoot.path, 'bin', 'cache', 'flutter', revision),
          ),
        );
        verifyNever(() => logger.info(any()));
      });

      test('emits JSON error when version is missing', () async {
        when(() => argResults.rest).thenReturn([]);

        final exitCode = await captureStdout(
          () => runJsonWithOverrides(command.run),
          captured: stdoutOutput,
        );

        expect(exitCode, equals(ExitCode.usage.code));
        final json = jsonDecode(stdoutOutput.first) as Map<String, dynamic>;
        expect(json['status'], equals('error'));
        final error = json['error'] as Map<String, dynamic>;
        expect(error['code'], equals('usage_error'));
      });
    });

    group('when --ohos is passed', () {
      late Directory flutterRoot;
      const ohosVersion = '3.41.9+ohos-1.0.4';
      const pin = OhosFlutterPin(
        pinId: '3.41.9',
        flutterVersion: '3.41.9+ohos-1.0.4-hotfix',
        communityTag: ohosVersion,
        engineRev: '78525a9665babf1ab638df2e82e6e027136aa5b8',
        artifactPath:
            'ohos-engine/78525a9665babf1ab638df2e82e6e027136aa5b8/'
            'ohos-arm64-release.zip',
        zipSha256: '6fa6a129a9fe81b43adbcfb0e25046975c89076b7cb88a4d12c487022bdf30b7',
      );

      setUp(() {
        flutterRoot = Directory.systemTemp.createTempSync();
        when(() => argResults.rest).thenReturn([ohosVersion]);
        when(() => argResults['ohos']).thenReturn(true);
        when(
          () => ohosFlutter.install(
            versionArg: ohosVersion,
            flutterRootArg: any(named: 'flutterRootArg'),
            force: any(named: 'force'),
          ),
        ).thenAnswer((_) async => (pin: pin, flutterRoot: flutterRoot));
      });

      tearDown(() {
        if (flutterRoot.existsSync()) {
          flutterRoot.deleteSync(recursive: true);
        }
      });

      test('installs OHOS engine via OhosFlutter', () async {
        final exitCode = await runWithOverrides(command.run);

        expect(exitCode, equals(ExitCode.success.code));
        verify(
          () => ohosFlutter.install(
            versionArg: ohosVersion,
            flutterRootArg: null,
            force: false,
          ),
        ).called(1);
        verifyNever(
          () => shorebirdFlutter.installRevision(
            revision: any(named: 'revision'),
          ),
        );
        verify(
          () => logger.info(any(that: contains('Installed OHOS Flutter'))),
        ).called(1);
      });
    });
  });
}
