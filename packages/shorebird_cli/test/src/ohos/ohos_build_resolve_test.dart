import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/ohos/ohos_build.dart';
import 'package:test/test.dart';

void main() {
  group('OhosBuildConfig.resolve', () {
    late Directory project;

    setUp(() {
      project = Directory.systemTemp.createTempSync('ohos_resolve_');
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
  });
}
