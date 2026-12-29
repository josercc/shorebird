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
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_flutter.dart';
import 'package:shorebird_cli/src/toolchain/flutterpatch_rc.dart';
import 'package:test/test.dart';

import '../../helpers.dart';
import '../../mocks.dart';

void main() {
  group(FlutterUseCommand, () {
    const version = '3.27.4';
    const revision = 'abc123def456789012345678901234567890abcd';

    late ArgResults argResults;
    late ShorebirdLogger logger;
    late ShorebirdEnv shorebirdEnv;
    late ShorebirdFlutter shorebirdFlutter;
    late FlutterUseCommand command;
    late Directory flutterDirectory;
    late Directory projectDir;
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
      projectDir = Directory.systemTemp.createTempSync('fp_use_proj_');
      shorebirdRoot = Directory.systemTemp.createTempSync('fp_use_root_');
      File(p.join(projectDir.path, 'pubspec.yaml')).writeAsStringSync(
        'name: demo\n',
      );
      Directory(
        p.join(shorebirdRoot.path, 'bin', 'cache', 'flutter', revision),
      ).createSync(recursive: true);

      command = runWithOverrides(FlutterUseCommand.new)
        ..testArgResults = argResults;

      when(() => argResults.rest).thenReturn([version]);
      when(() => argResults['ohos']).thenReturn(false);
      when(() => argResults['force']).thenReturn(false);
      when(() => argResults['flutter-root']).thenReturn(null);
      when(() => shorebirdEnv.flutterDirectory).thenReturn(flutterDirectory);
      when(() => shorebirdEnv.shorebirdRoot).thenReturn(shorebirdRoot);
      when(
        () => shorebirdEnv.findNearestAncestor(
          where: any(named: 'where'),
          cwd: any(named: 'cwd'),
        ),
      ).thenAnswer((invocation) {
        final where =
            invocation.namedArguments[#where] as File? Function(String);
        final cwd =
            invocation.namedArguments[#cwd] as Directory? ?? projectDir;
        Directory? prev;
        var dir = cwd;
        while (prev?.path != dir.path) {
          final file = where(dir.path);
          if (file?.existsSync() ?? false) return file;
          prev = dir;
          dir = dir.parent;
        }
        return null;
      });
      when(
        () => shorebirdEnv.getFlutterProjectRoot(),
      ).thenReturn(projectDir);
      when(
        () => shorebirdEnv.getShorebirdProjectRoot(),
      ).thenReturn(projectDir);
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
      for (final dir in [flutterDirectory, projectDir, shorebirdRoot]) {
        if (dir.existsSync()) {
          dir.deleteSync(recursive: true);
        }
      }
    });

    test('has correct name and description', () {
      expect(command.name, equals('use'));
      expect(command.description, contains('.flutterpatchrc'));
      expect(command.description, contains('--ohos'));
    });

    test('exits with usage when version is missing', () async {
      when(() => argResults.rest).thenReturn([]);

      final exitCode = await runWithOverrides(command.run);

      expect(exitCode, equals(ExitCode.usage.code));
    });

    test('exits with usage when no project root', () async {
      when(() => shorebirdEnv.getFlutterProjectRoot()).thenReturn(null);
      when(() => shorebirdEnv.getShorebirdProjectRoot()).thenReturn(null);

      final exitCode = await runWithOverrides(command.run);

      expect(exitCode, equals(ExitCode.usage.code));
      verify(
        () => logger.err(any(that: contains('No Flutter/Shorebird project'))),
      ).called(1);
    });

    test('exits with software when version is not found', () async {
      when(
        () => shorebirdFlutter.resolveFlutterRevision(version),
      ).thenAnswer((_) async => null);

      final exitCode = await runWithOverrides(command.run);

      expect(exitCode, equals(ExitCode.software.code));
    });

    test('exits with software when install fails', () async {
      when(
        () => shorebirdFlutter.installRevision(revision: revision),
      ).thenThrow(Exception('install failed'));

      final exitCode = await runWithOverrides(command.run);

      expect(exitCode, equals(ExitCode.software.code));
    });

    test('installs and writes project .flutterpatchrc', () async {
      final exitCode = await runWithOverrides(command.run);

      expect(exitCode, equals(ExitCode.success.code));
      verifyNever(() => shorebirdEnv.setFlutterRevision(any()));
      verifyInOrder([
        () => shorebirdFlutter.ensureDefaultFlutterInstalled(),
        () => shorebirdFlutter.fetchRemoteRefs(),
        () => shorebirdFlutter.resolveFlutterRevision(version),
        () => shorebirdFlutter.installRevision(revision: revision),
        () => logger.info(any(that: contains('Project Flutter $version'))),
      ]);

      final rcFile = File(p.join(projectDir.path, flutterpatchRcFileName));
      expect(rcFile.existsSync(), isTrue);
      final rc = FlutterpatchRc.fromJson(
        jsonDecode(rcFile.readAsStringSync()) as Map<String, dynamic>,
      );
      expect(rc.flutter, equals(version));
      expect(rc.flutterRevision, equals(revision));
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
          },
        );
      }

      setUp(() {
        stdoutOutput = [];
        command = runJsonWithOverrides(FlutterUseCommand.new)
          ..testArgResults = argResults;
      });

      test('emits JSON success with project scope', () async {
        final exitCode = await captureStdout(
          () => runJsonWithOverrides(command.run),
          captured: stdoutOutput,
        );

        expect(exitCode, equals(ExitCode.success.code));
        final json = jsonDecode(stdoutOutput.first) as Map<String, dynamic>;
        expect(json['status'], equals('success'));
        final data = json['data'] as Map<String, dynamic>;
        expect(data['scope'], equals('project'));
        expect(data['version'], equals(version));
        expect(data['revision'], equals(revision));
        expect(data['config'], contains(flutterpatchRcFileName));
        verifyNever(() => logger.info(any()));
      });
    });
  });
}
