import 'dart:io';

import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/ohos/ohos_build.dart';
import 'package:test/test.dart';

import '../mocks.dart';

void main() {
  group('OhosBuildConfig.resolve', () {
    late Directory project;
    late ShorebirdLogger logger;

    R runWithOverrides<R>(R Function() body) {
      return runScoped(
        body,
        values: {loggerRef.overrideWith(() => logger)},
      );
    }

    setUp(() {
      project = Directory.systemTemp.createTempSync('ohos_resolve_');
      logger = MockShorebirdLogger();
      when(() => logger.info(any())).thenReturn(null);
      when(() => logger.detail(any())).thenReturn(null);
      when(() => logger.warn(any())).thenReturn(null);
    });

    tearDown(() {
      if (project.existsSync()) {
        project.deleteSync(recursive: true);
      }
    });

    test('fails without ohos/ directory', () {
      File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync('name: x\n');
      expect(
        () => OhosBuildConfig.resolve(projectRoot: project),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('Missing HarmonyOS project'),
          ),
        ),
      );
    });

    test('fails without bundleName when ohos/ has no app.json5', () {
      File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync('name: x\n');
      Directory(p.join(project.path, 'ohos')).createSync();
      expect(
        () => OhosBuildConfig.resolve(projectRoot: project),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('bundleName'),
          ),
        ),
      );
    });

    test('accepts external ohos project via resolve(ohosProject:)', () {
      File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync('name: x\n');
      final externalOhos = Directory(p.join(project.path, 'sibling_ohos'))
        ..createSync();
      final appJson = File(
        p.join(externalOhos.path, 'AppScope', 'app.json5'),
      )..createSync(recursive: true);
      appJson.writeAsStringSync('{"app":{"bundleName":"com.external.hm"}}');

      Object? error;
      OhosBuildConfig? cfg;
      try {
        cfg = OhosBuildConfig.resolve(
          projectRoot: project,
          ohosProject: externalOhos,
        );
      } on Object catch (e) {
        error = e;
      }
      // May fail later (no Flutter SDK in zone) — must resolve ohos path.
      if (cfg != null) {
        expect(cfg.ohosProject.path, equals(externalOhos.path));
        expect(cfg.bundleName, equals('com.external.hm'));
      } else {
        expect('$error', isNot(contains('Missing HarmonyOS project')));
        expect('$error', isNot(contains('bundleName')));
      }
    });

    test('does not require shorebird.yaml ohos.workspace', () {
      File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync('name: x\n');
      File(p.join(project.path, 'shorebird.yaml')).writeAsStringSync(
        'app_id: test\nbase_url: http://127.0.0.1:8080\n',
      );
      final appJson = File(
        p.join(project.path, 'ohos', 'AppScope', 'app.json5'),
      )..createSync(recursive: true);
      appJson.writeAsStringSync('{"app":{"bundleName":"com.demo.hm"}}');

      // May fail later (no Flutter SDK in zone) — must not fail on workspace.
      Object? error;
      try {
        OhosBuildConfig.resolve(projectRoot: project);
      } on Object catch (e) {
        error = e;
      }
      final message = '$error';
      expect(message, isNot(contains('FLUTTERPATCH_OHOS_WORKSPACE')));
      expect(message, isNot(contains('ohos workspace')));
      expect(message, isNot(contains('out_app not configured')));
      expect(message, isNot(contains('build_script not configured')));
    });

    test('findBuiltApp picks newest .app under build/ohos/app', () {
      final appDir = Directory(p.join(project.path, 'build', 'ohos', 'app'))
        ..createSync(recursive: true);
      final older = File(p.join(appDir.path, 'old.app'))
        ..writeAsStringSync('old');
      sleep(const Duration(milliseconds: 20));
      final newer = File(p.join(appDir.path, 'new.app'))
        ..writeAsStringSync('new');
      // Touch newer explicitly on filesystems with coarse mtime.
      newer.setLastModifiedSync(DateTime.now().add(const Duration(seconds: 2)));
      older.setLastModifiedSync(DateTime.now().subtract(const Duration(days: 1)));

      final found = OhosBuildConfig.findBuiltApp(project);
      expect(found?.path, equals(newer.path));
    });

    test('findBuiltApp falls back to ohos/build/outputs', () {
      final outDir = Directory(
        p.join(project.path, 'ohos', 'build', 'outputs', 'default'),
      )..createSync(recursive: true);
      final app = File(p.join(outDir.path, 'ohos-default-unsigned.app'))
        ..writeAsStringSync('app');

      final found = OhosBuildConfig.findBuiltApp(project);
      expect(found?.path, equals(app.path));
    });

    test('findBuiltApp prefers signed over unsigned', () {
      final outDir = Directory(
        p.join(project.path, 'ohos', 'build', 'outputs', 'default'),
      )..createSync(recursive: true);
      final unsigned = File(p.join(outDir.path, 'ohos-default-unsigned.app'))
        ..writeAsStringSync('u');
      final signed = File(p.join(outDir.path, 'ohos-default-signed.app'))
        ..writeAsStringSync('s');
      unsigned.setLastModifiedSync(DateTime.now().add(const Duration(hours: 1)));
      signed.setLastModifiedSync(DateTime.now());

      final found = OhosBuildConfig.findBuiltApp(project);
      expect(found?.path, equals(signed.path));
    });

    test('normalizeDottedAppArtifacts renames leading-dot Hvigor .app', () {
      final ohos = Directory(p.join(project.path, 'ohos'))
        ..createSync(recursive: true);
      final outDir = Directory(
        p.join(ohos.path, 'build', 'outputs', 'default'),
      )..createSync(recursive: true);
      final dotted = File(p.join(outDir.path, '.ohos-default-signed.app'))
        ..writeAsStringSync('signed');
      File(p.join(outDir.path, '.ohos-default-unsigned.app'))
          .writeAsStringSync('unsigned');

      final renamed = OhosBuildConfig.normalizeDottedAppArtifacts(ohos);
      expect(renamed, hasLength(2));
      expect(dotted.existsSync(), isFalse);

      final signed = File(p.join(outDir.path, 'ohos-default-signed.app'));
      final unsigned = File(p.join(outDir.path, 'ohos-default-unsigned.app'));
      expect(signed.existsSync(), isTrue);
      expect(unsigned.existsSync(), isTrue);

      final found = OhosBuildConfig.findBuiltApp(project, ohosProject: ohos);
      expect(found?.path, equals(signed.path));
    });

    test('findBuiltApp finds module ephemeral .ohos outputs', () {
      // Configured host (shorebird.yaml ohos:) with no app artifact…
      final host = Directory(p.join(project.path, 'host_ohos'))
        ..createSync(recursive: true);
      // …while flutter build app wrote under the module ephemeral host.
      final ephemeralOut = Directory(
        p.join(project.path, '.ohos', 'build', 'outputs', 'default'),
      )..createSync(recursive: true);
      final signed = File(
        p.join(ephemeralOut.path, 'ohos-default-signed.app'),
      )..writeAsStringSync('signed');

      final found = OhosBuildConfig.findBuiltApp(
        project,
        ohosProject: host,
      );
      expect(found?.path, equals(signed.path));
    });

    test(
      'normalizeDottedAppArtifacts scans module .ohos when projectRoot set',
      () {
        final host = Directory(p.join(project.path, 'host_ohos'))
          ..createSync(recursive: true);
        final ephemeralOut = Directory(
          p.join(project.path, '.ohos', 'build', 'outputs', 'default'),
        )..createSync(recursive: true);
        final dotted = File(
          p.join(ephemeralOut.path, '.ohos-default-signed.app'),
        )..writeAsStringSync('signed');

        final renamed = OhosBuildConfig.normalizeDottedAppArtifacts(
          host,
          projectRoot: project,
        );
        expect(renamed, hasLength(1));
        expect(dotted.existsSync(), isFalse);

        final signed = File(
          p.join(ephemeralOut.path, 'ohos-default-signed.app'),
        );
        expect(signed.existsSync(), isTrue);

        final found = OhosBuildConfig.findBuiltApp(
          project,
          ohosProject: host,
        );
        expect(found?.path, equals(signed.path));
      },
    );

    test('appArtifactBasename strips leading dots', () {
      expect(
        OhosBuildConfig.appArtifactBasename(
          File('/tmp/.ohos-default-signed.app'),
        ),
        equals('ohos-default-signed.app'),
      );
      expect(
        OhosBuildConfig.appArtifactBasename(
          File('/tmp/ohos-default-signed.app'),
        ),
        equals('ohos-default-signed.app'),
      );
    });

    test('clearStaleAppArtifacts removes staged and outputs .app files', () {
      final staged = Directory(p.join(project.path, 'build', 'ohos', 'app'))
        ..createSync(recursive: true);
      final stagedApp = File(p.join(staged.path, 'ohos-default-signed.app'))
        ..writeAsStringSync('staged');
      final outDir = Directory(
        p.join(project.path, '.ohos', 'build', 'outputs', 'default'),
      )..createSync(recursive: true);
      final outApp = File(p.join(outDir.path, 'ohos-default-signed.app'))
        ..writeAsStringSync('out');

      runWithOverrides(
        () => OhosBuildConfig.clearStaleAppArtifacts(project),
      );
      expect(stagedApp.existsSync(), isFalse);
      expect(outApp.existsSync(), isFalse);
    });

    test('assertPackagedVersionMatches no-ops without expected version', () {
      final app = File(p.join(project.path, 'dummy.app'))
        ..writeAsStringSync('x');
      expect(
        () => runWithOverrides(
          () => OhosBuildConfig.assertPackagedVersionMatches(app),
        ),
        returnsNormally,
      );
    });

    test('assertPackagedVersionMatches accepts matching pack.info', () {
      final app = _writeAppWithPackInfo(
        project,
        versionName: '4.0.0',
        versionCode: 11,
      );
      expect(
        () => runWithOverrides(
          () => OhosBuildConfig.assertPackagedVersionMatches(
            app,
            versionName: '4.0.0',
            versionCode: '11',
          ),
        ),
        returnsNormally,
      );
      expect(OhosBuildConfig.readVersionFromApp(app), equals('4.0.0+11'));
    });

    test('assertPackagedVersionMatches fails on mismatch', () {
      final app = _writeAppWithPackInfo(
        project,
        versionName: '1.0.0',
        versionCode: 1000000,
      );
      expect(
        () => runWithOverrides(
          () => OhosBuildConfig.assertPackagedVersionMatches(
            app,
            versionName: '4.0.0',
            versionCode: '1',
          ),
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('does not match CLI build args'),
          ),
        ),
      );
    });
  });

  group('OhosBuildConfig.ensureEditableOhosLink', () {
    late Directory project;
    late ShorebirdLogger logger;

    R runWithOverrides<R>(R Function() body) {
      return runScoped(
        body,
        values: {loggerRef.overrideWith(() => logger)},
      );
    }

    setUp(() {
      project = Directory.systemTemp.createTempSync('ohos_link_');
      logger = MockShorebirdLogger();
      when(() => logger.info(any())).thenReturn(null);
      when(() => logger.detail(any())).thenReturn(null);
      when(() => logger.warn(any())).thenReturn(null);
    });

    tearDown(() {
      if (project.existsSync()) {
        project.deleteSync(recursive: true);
      }
    });

    String canon(String path) =>
        p.normalize(Directory(path).resolveSymbolicLinksSync());

    test('creates symlink when ohos/ is missing', () {
      final host = Directory(p.join(project.path, 'sibling_ohos'))
        ..createSync();
      runWithOverrides(
        () => OhosBuildConfig.ensureEditableOhosLink(
          projectRoot: project,
          ohosProject: host,
        ),
      );
      final link = Link(p.join(project.path, 'ohos'));
      expect(link.existsSync(), isTrue);
      expect(canon(link.path), equals(canon(host.path)));
    });

    test('no-ops when symlink already points at host', () {
      final host = Directory(p.join(project.path, 'sibling_ohos'))
        ..createSync();
      Link(p.join(project.path, 'ohos')).createSync('sibling_ohos');
      runWithOverrides(
        () => OhosBuildConfig.ensureEditableOhosLink(
          projectRoot: project,
          ohosProject: host,
        ),
      );
      expect(canon(p.join(project.path, 'ohos')), equals(canon(host.path)));
    });

    test('updates symlink when it points elsewhere', () {
      final wrong = Directory(p.join(project.path, 'wrong_ohos'))..createSync();
      final host = Directory(p.join(project.path, 'sibling_ohos'))
        ..createSync();
      Link(p.join(project.path, 'ohos')).createSync('wrong_ohos');
      expect(canon(p.join(project.path, 'ohos')), equals(canon(wrong.path)));

      runWithOverrides(
        () => OhosBuildConfig.ensureEditableOhosLink(
          projectRoot: project,
          ohosProject: host,
        ),
      );
      expect(canon(p.join(project.path, 'ohos')), equals(canon(host.path)));
    });

    test('fails when real ohos/ directory is not the host', () {
      Directory(p.join(project.path, 'ohos')).createSync();
      final host = Directory(p.join(project.path, 'sibling_ohos'))
        ..createSync();
      expect(
        () => runWithOverrides(
          () => OhosBuildConfig.ensureEditableOhosLink(
            projectRoot: project,
            ohosProject: host,
          ),
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('real `ohos/`'),
          ),
        ),
      );
    });

    test('no-ops when host is already projectRoot/ohos', () {
      final host = Directory(p.join(project.path, 'ohos'))..createSync();
      expect(
        () => runWithOverrides(
          () => OhosBuildConfig.ensureEditableOhosLink(
            projectRoot: project,
            ohosProject: host,
          ),
        ),
        returnsNormally,
      );
      expect(
        FileSystemEntity.typeSync(
          p.join(project.path, 'ohos'),
          followLinks: false,
        ),
        equals(FileSystemEntityType.directory),
      );
    });

    test('fails when configured host directory is missing', () {
      final missing = Directory(p.join(project.path, 'missing_ohos'));
      expect(
        () => runWithOverrides(
          () => OhosBuildConfig.ensureEditableOhosLink(
            projectRoot: project,
            ohosProject: missing,
          ),
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('Configured HarmonyOS host missing'),
          ),
        ),
      );
    });
  });
}

File _writeAppWithPackInfo(
  Directory project, {
  required String versionName,
  required int versionCode,
}) {
  final dir = Directory(p.join(project.path, 'app_fixture'))
    ..createSync(recursive: true);
  final pack = File(p.join(dir.path, 'pack.info'))
    ..writeAsStringSync(
      '{"summary":{"app":{"bundleName":"com.demo.hm",'
      '"version":{"code":$versionCode,"name":"$versionName"}}}}',
    );
  final app = File(p.join(project.path, 'fixture.app'));
  final zip = Process.runSync('zip', ['-qj', app.path, pack.path]);
  expect(zip.exitCode, equals(0), reason: zip.stderr);
  return app;
}
