import 'dart:io';

import 'package:shorebird_cli/src/ota/check_ota.dart';
import 'package:shorebird_cli/src/ota/ignore_rules.dart';
import 'package:shorebird_cli/src/ota/scan_assets.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('FlutterPatchIgnore', () {
    test('isIgnoredSnapshotPath also matches package-relative path', () {
      final ignore = FlutterPatchIgnore.parse('android/**\n');
      expect(
        ignore.isIgnoredSnapshotPath(
          'package:dep_pkg/android/src/main/java/P.java',
        ),
        isTrue,
      );
      expect(
        ignore.isIgnoredSnapshotPath('package:dep_pkg/lib/x.dart'),
        isFalse,
      );
    });

    test('parses comments and blank lines', () {
      final ignore = FlutterPatchIgnore.parse('''
# comment
lib/generated/**

*.g.dart

package:foo/**
''');
      expect(ignore.ruleCount, 3);
      expect(ignore.isIgnored('lib/generated/a.dart'), isTrue);
      expect(ignore.isIgnored('lib/main.dart'), isFalse);
      expect(ignore.isIgnored('lib/foo.g.dart'), isTrue);
      expect(ignore.isIgnored('package:foo/lib/x.dart'), isTrue);
      expect(ignore.isIgnored('package:bar/lib/x.dart'), isFalse);
    });

    test('platform sections filter rules by platform', () {
      const contents = '''
# shared
unityLibrary

[android]
android/key.properties
GeneratedPluginRegistrant.java

[ios]
frameworks/
Pods/

[ohos]
oh_modules/
local.properties
''';
      final android = FlutterPatchIgnore.parse(contents, platform: 'android');
      expect(android.platform, 'android');
      expect(android.isIgnored('unityLibrary/x.so'), isTrue);
      expect(android.isIgnored('android/key.properties'), isTrue);
      expect(android.isIgnored('GeneratedPluginRegistrant.java'), isTrue);
      expect(android.isIgnored('frameworks/Foo.framework/Foo'), isFalse);
      expect(android.isIgnored('Pods/Headers/x.h'), isFalse);
      expect(android.isIgnored('oh_modules/x'), isFalse);

      final ios = FlutterPatchIgnore.parse(contents, platform: 'ios');
      expect(ios.platform, 'ios');
      expect(ios.isIgnored('unityLibrary/x.so'), isTrue);
      expect(ios.isIgnored('frameworks/Foo.framework/Foo'), isTrue);
      expect(ios.isIgnored('Pods/Headers/x.h'), isTrue);
      expect(ios.isIgnored('android/key.properties'), isFalse);
      expect(ios.isIgnored('GeneratedPluginRegistrant.java'), isFalse);
      expect(ios.isIgnored('oh_modules/x'), isFalse);

      final ohos = FlutterPatchIgnore.parse(contents, platform: 'ohos');
      expect(ohos.platform, 'ohos');
      expect(ohos.isIgnored('unityLibrary/x.so'), isTrue);
      expect(ohos.isIgnored('oh_modules/x'), isTrue);
      expect(ohos.isIgnored('local.properties'), isTrue);
      expect(ohos.isIgnored('android/key.properties'), isFalse);
      expect(ohos.isIgnored('frameworks/Foo.framework/Foo'), isFalse);

      // No platform → all sections apply.
      final all = FlutterPatchIgnore.parse(contents);
      expect(all.isIgnored('android/key.properties'), isTrue);
      expect(all.isIgnored('frameworks/Foo.framework/Foo'), isTrue);
      expect(all.isIgnored('oh_modules/x'), isTrue);
    });

    test('supports negation', () {
      final ignore = FlutterPatchIgnore.parse('''
lib/generated/**
!lib/generated/keep.dart
''');
      expect(ignore.isIgnored('lib/generated/a.dart'), isTrue);
      expect(ignore.isIgnored('lib/generated/keep.dart'), isFalse);
    });

    test('directory trailing slash matches children', () {
      final ignore = FlutterPatchIgnore.parse('assets/tmp/\n');
      expect(ignore.isIgnored('assets/tmp/a.png'), isTrue);
      expect(ignore.isIgnored('assets/ok.png'), isFalse);
    });

    test('basename rules match files and directory trees', () {
      final ignore = FlutterPatchIgnore.parse('''
aar
local.properties
key.properties
unityAndroid
unityLibrary
frameworks
''');
      expect(ignore.isIgnored('local.properties'), isTrue);
      expect(ignore.isIgnored('app/local.properties'), isTrue);
      expect(ignore.isIgnored('key.properties'), isTrue);
      expect(ignore.isIgnored('unityAndroid'), isTrue);
      expect(ignore.isIgnored('unityAndroid/src/Foo.java'), isTrue);
      expect(ignore.isIgnored('unityLibrary/libs/x.so'), isTrue);
      expect(ignore.isIgnored('frameworks/Foo.framework/Foo'), isTrue);
      expect(ignore.isIgnored('aar/foo.jar'), isTrue);
      expect(ignore.isIgnored('lib/main.dart'), isFalse);
      expect(ignore.isIgnored('app/src/main/AndroidManifest.xml'), isFalse);
    });

    test('load walks up to parent .flutterpatchignore', () {
      final root = Directory.systemTemp.createTempSync(
        'flutterpatch_ignore_walk_',
      );
      addTearDown(() => root.deleteSync(recursive: true));
      final flutter = Directory(p.join(root.path, 'metaapp_flutter'))
        ..createSync();
      File(
        p.join(root.path, '.flutterpatchignore'),
      ).writeAsStringSync('unityLibrary\n');

      final ignore = FlutterPatchIgnore.load(flutter.path);
      expect(ignore.filePath, isNotNull);
      expect(ignore.isIgnored('unityLibrary/x.java'), isTrue);
    });

    test('load missing file is empty', () {
      final dir = Directory.systemTemp.createTempSync('flutterpatch_ignore_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final ignore = FlutterPatchIgnore.load(dir.path);
      expect(ignore.isEmpty, isTrue);
      expect(ignore.filePath, isNull);
    });

    test('loadUnsupported reads .flutterpatch-unsupported-resources', () {
      final dir = Directory.systemTemp.createTempSync('flutterpatch_unsup_');
      addTearDown(() => dir.deleteSync(recursive: true));
      File(
        p.join(dir.path, '.flutterpatch-unsupported-resources'),
      ).writeAsStringSync('assets/fonts/**\n');
      File(
        p.join(dir.path, '.flutterpatchignore'),
      ).writeAsStringSync('assets/tmp/**\n');

      final unsupported = FlutterPatchIgnore.loadUnsupported(dir.path);
      expect(
        unsupported.filePath,
        endsWith('.flutterpatch-unsupported-resources'),
      );
      expect(unsupported.isIgnored('assets/fonts/a.ttf'), isTrue);
      expect(unsupported.isIgnored('assets/tmp/x.png'), isFalse);

      final ignore = FlutterPatchIgnore.load(dir.path);
      expect(ignore.isIgnored('assets/tmp/x.png'), isTrue);
      expect(ignore.isIgnored('assets/fonts/a.ttf'), isFalse);
    });
  });

  group('scan respects .flutterpatchignore', () {
    late Directory tmp;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('flutterpatch_ignore_scan_');
    });

    tearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    Future<Directory> makeApp() async {
      final flutter = Directory(p.join(tmp.path, 'app'))..createSync();
      File(p.join(flutter.path, 'pubspec.yaml')).writeAsStringSync('''
name: demo
flutter:
  assets:
    - assets/a.png
    - assets/skip.png
''');
      File(p.join(flutter.path, 'lib', 'main.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('void main() {}');
      File(p.join(flutter.path, 'lib', 'generated', 'x.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('class X {}');
      File(p.join(flutter.path, 'assets', 'a.png'))
        ..createSync(recursive: true)
        ..writeAsStringSync('a');
      File(p.join(flutter.path, 'assets', 'skip.png'))
        ..createSync(recursive: true)
        ..writeAsStringSync('skip');

      Directory(p.join(flutter.path, '.dart_tool')).createSync();
      File(
        p.join(flutter.path, '.dart_tool', 'package_config.json'),
      ).writeAsStringSync(jsonPackageConfig(flutter.path));
      File(p.join(flutter.path, 'pubspec.lock')).writeAsStringSync('''
packages:
  demo:
    dependency: "direct main"
    description:
      path: "."
      relative: true
    source: path
    version: "0.0.0"
''');
      return flutter;
    }

    test('compare skips paths ignored locally even if in baseline', () async {
      final flutter = await makeApp();
      final android = Directory(p.join(tmp.path, 'android'))..createSync();
      File(
          p.join(
            android.path,
            'app',
            'src',
            'main',
            'kotlin',
            'MainActivity.kt',
          ),
        )
        ..createSync(recursive: true)
        ..writeAsStringSync('class MainActivity');
      File(p.join(android.path, 'unityLibrary', 'src', 'Foo.java'))
        ..createSync(recursive: true)
        ..writeAsStringSync('class Foo {}');

      final out = p.join(tmp.path, 'snap.json');
      await checkOta(
        flutterDir: flutter.path,
        androidDir: android.path,
        outPath: out,
      );

      // After baseline includes unityLibrary, ignore it locally.
      File(
        p.join(flutter.path, '.flutterpatchignore'),
      ).writeAsStringSync('unityLibrary\n');
      File(
        p.join(android.path, 'unityLibrary', 'src', 'Foo.java'),
      ).writeAsStringSync('class Foo { void changed() {} }');

      final result = await checkOta(
        flutterDir: flutter.path,
        androidDir: android.path,
        outPath: out,
        writeSnapshot: false,
      );

      expect(
        result.changes.any((c) => c.path.contains('unityLibrary')),
        isFalse,
        reason: 'ignored paths must not participate in comparison',
      );
      expect(result.blockingChanges, isEmpty);
      expect(result.hasChanges, isFalse);
      expect(result.otaSupported, isFalse);
    });

    test('checkOta skips ignored dart and assets', () async {
      final flutter = await makeApp();
      File(p.join(flutter.path, '.flutterpatchignore')).writeAsStringSync('''
lib/generated/**
assets/skip.png
''');

      final result = await checkOta(
        flutterDir: flutter.path,
        writeSnapshot: false,
        skipLocalBaseline: true,
      );
      final paths = result.snapshot.files.map((f) => f.path).toSet();
      expect(paths, contains('lib/main.dart'));
      expect(paths, contains('assets/a.png'));
      expect(paths, isNot(contains('lib/generated/x.dart')));
      expect(paths, isNot(contains('assets/skip.png')));
    });

    test('compare skips paths ignored by current rules', () {
      final baseline = OtaSnapshot(
        flutterDir: '/app',
        files: [
          OtaFileEntry(
            path: 'UnityLibrary/Classes/A.h',
            hash: 'old',
            size: 1,
            category: 'ios',
          ),
          OtaFileEntry(
            path: 'Runner/AppDelegate.swift',
            hash: 'a1',
            size: 1,
            category: 'ios',
          ),
          OtaFileEntry(
            path: 'lib/main.dart',
            hash: 'd1',
            size: 1,
            category: 'flutter_dart',
          ),
        ],
      );
      final current = OtaSnapshot(
        flutterDir: '/app',
        files: [
          OtaFileEntry(
            path: 'Runner/AppDelegate.swift',
            hash: 'a2',
            size: 1,
            category: 'ios',
          ),
          OtaFileEntry(
            path: 'lib/main.dart',
            hash: 'd2',
            size: 1,
            category: 'flutter_dart',
          ),
        ],
      );
      final ignore = FlutterPatchIgnore.parse('UnityLibrary/\n');

      final changes = compareOtaSnapshots(baseline, current, ignore: ignore);
      expect(
        changes.map((c) => c.path),
        isNot(contains('UnityLibrary/Classes/A.h')),
      );
      expect(
        changes.any(
          (c) =>
              c.path == 'Runner/AppDelegate.swift' &&
              c.kind == FileChangeKind.modified,
        ),
        isTrue,
      );
      expect(
        changes.any(
          (c) => c.path == 'lib/main.dart' && c.kind == FileChangeKind.modified,
        ),
        isTrue,
      );
    });

    test('scanFlutterAssets skips ignored assets', () async {
      final flutter = await makeApp();
      File(p.join(flutter.path, '.flutterpatchignore')).writeAsStringSync('''
assets/skip.png
''');

      final result = await scanFlutterAssets(
        appDir: flutter.path,
        writeConfig: false,
      );
      final paths = result.resources.map((r) => r.path).toSet();
      expect(paths, contains('assets/a.png'));
      expect(paths, isNot(contains('assets/skip.png')));
    });

    test('scanFlutterAssets keeps unsupported-listed assets', () async {
      final flutter = await makeApp();
      File(
        p.join(flutter.path, '.flutterpatch-unsupported-resources'),
      ).writeAsStringSync('''
assets/skip.png
''');

      final result = await scanFlutterAssets(
        appDir: flutter.path,
        writeConfig: false,
      );
      final paths = result.resources.map((r) => r.path).toSet();
      expect(paths, contains('assets/a.png'));
      expect(paths, contains('assets/skip.png'));
    });
  });

  group('SupportedResourceExtensions', () {
    test('parse accepts dotted and bare extensions', () {
      final supported = SupportedResourceExtensions.parse('''
# comment

.png
JPG
*.webp
''');
      expect(supported.isSupportedPath('a.PNG'), isTrue);
      expect(supported.isSupportedPath('dir/a.jpg'), isTrue);
      expect(supported.isSupportedPath('a.webp'), isTrue);
      expect(supported.isSupportedPath('a.txt'), isFalse);
      expect(supported.isSupportedPath('README'), isFalse);
    });

    test('empty file falls back to image video and audio defaults', () {
      final supported = SupportedResourceExtensions.parse('# only comments\n');
      expect(supported.isSupportedPath('a.png'), isTrue);
      expect(supported.isSupportedPath('clip.mp4'), isTrue);
      expect(supported.isSupportedPath('a.mp3'), isTrue);
      expect(supported.isSupportedPath('fonts/a.ttf'), isFalse);
      expect(supported.isSupportedPath('a.txt'), isFalse);
    });

    test('load reads a project file and ensureFile writes defaults', () {
      final dir = Directory.systemTemp.createTempSync('supported_ext_');
      addTearDown(() => dir.deleteSync(recursive: true));
      File(
        p.join(dir.path, flutterPatchSupportedResourcesFileName),
      ).writeAsStringSync('.svg\n');

      final loaded = SupportedResourceExtensions.load(dir.path);
      expect(loaded.filePath, endsWith(flutterPatchSupportedResourcesFileName));
      expect(loaded.isSupportedPath('icon.svg'), isTrue);
      expect(loaded.isSupportedPath('icon.png'), isFalse);

      final other = Directory.systemTemp.createTempSync('supported_ext_new_');
      addTearDown(() => other.deleteSync(recursive: true));
      final created = SupportedResourceExtensions.load(
        other.path,
        ensureFile: true,
      );
      expect(
        File(
          p.join(other.path, flutterPatchSupportedResourcesFileName),
        ).existsSync(),
        isTrue,
      );
      expect(created.isSupportedPath('a.png'), isTrue);
      expect(created.extensionCount, defaultSupportedResourceExtensions.length);
    });
  });
}

String jsonPackageConfig(String appRoot) {
  final rootUri = Uri.directory(appRoot).toString();
  return '''
{
  "configVersion": 2,
  "packages": [
    {
      "name": "demo",
      "rootUri": "$rootUri",
      "packageUri": "lib/"
    }
  ]
}
''';
}
