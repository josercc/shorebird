import 'dart:convert';
import 'dart:io';

import 'package:shorebird_cli/src/ota/check_ota.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('meta_ota_check_ota_');
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  Future<Directory> makeApp({bool withDep = false}) async {
    final flutter = Directory(p.join(tmp.path, 'app'))..createSync();
    final android = Directory(p.join(tmp.path, 'android'))..createSync();
    final ios = Directory(p.join(tmp.path, 'ios'))..createSync();
    final ohos = Directory(p.join(tmp.path, 'ohos'))..createSync();

    final depsYaml = withDep
        ? '''
dependencies:
  dep_pkg:
    path: ../dep_pkg
'''
        : '';

    File(p.join(flutter.path, 'pubspec.yaml')).writeAsStringSync('''
name: demo
$depsYaml
flutter:
  assets:
    - assets/a.png
''');
    File(p.join(flutter.path, 'lib', 'main.dart'))
      ..createSync(recursive: true)
      ..writeAsStringSync("void main() {}");
    File(p.join(flutter.path, 'assets', 'a.png'))
      ..createSync(recursive: true)
      ..writeAsStringSync('asset-v1');

    File(p.join(android.path, 'app', 'src', 'main', 'AndroidManifest.xml'))
      ..createSync(recursive: true)
      ..writeAsStringSync('<manifest/>');
    File(
        p.join(android.path, 'app', 'src', 'main', 'kotlin', 'MainActivity.kt'),
      )
      ..createSync(recursive: true)
      ..writeAsStringSync('class MainActivity');

    File(p.join(ios.path, 'Runner', 'AppDelegate.swift'))
      ..createSync(recursive: true)
      ..writeAsStringSync('import Flutter');
    File(p.join(ios.path, 'Podfile')).writeAsStringSync('platform :ios');

    File(p.join(ohos.path, 'entry', 'src', 'main', 'module.json5'))
      ..createSync(recursive: true)
      ..writeAsStringSync('{ "module": {} }');
    File(
        p.join(
          ohos.path,
          'entry',
          'src',
          'main',
          'ets',
          'entryability',
          'EntryAbility.ets',
        ),
      )
      ..createSync(recursive: true)
      ..writeAsStringSync('export default class EntryAbility {}');

    final packages = <Map<String, String>>[
      {'name': 'demo', 'rootUri': '../', 'packageUri': 'lib/'},
    ];

    if (withDep) {
      final dep = Directory(p.join(tmp.path, 'dep_pkg'))..createSync();
      File(p.join(dep.path, 'pubspec.yaml')).writeAsStringSync('''
name: dep_pkg
flutter:
  assets:
    - assets/icon.png
''');
      File(p.join(dep.path, 'lib', 'dep.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('class Dep {}');
      File(p.join(dep.path, 'assets', 'icon.png'))
        ..createSync(recursive: true)
        ..writeAsStringSync('png-v1');
      File(p.join(dep.path, 'android', 'src', 'main', 'java', 'P.java'))
        ..createSync(recursive: true)
        ..writeAsStringSync('class P {}');
      File(p.join(dep.path, 'ohos', 'src', 'main', 'ets', 'Plugin.ets'))
        ..createSync(recursive: true)
        ..writeAsStringSync('export class Plugin {}');

      File(p.join(flutter.path, 'pubspec.lock')).writeAsStringSync('''
packages:
  dep_pkg:
    dependency: "direct main"
    description:
      path: "../dep_pkg"
      relative: true
    source: path
    version: "0.0.0"
''');
      packages.add({
        'name': 'dep_pkg',
        'rootUri': p.toUri(dep.path).toString(),
        'packageUri': 'lib/',
      });
    }

    File(p.join(flutter.path, '.dart_tool', 'package_config.json'))
      ..createSync(recursive: true)
      ..writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert({
          'configVersion': 2,
          'packages': packages,
        }),
      );

    return flutter;
  }

  test('first scan writes baseline without comparison', () async {
    final flutter = await makeApp();
    final android = p.join(tmp.path, 'android');
    final ios = p.join(tmp.path, 'ios');
    final out = p.join(tmp.path, 'snap.json');

    final result = await checkOta(
      flutterDir: flutter.path,
      androidDir: android,
      iosDir: ios,
      outPath: out,
    );

    expect(result.hasBaseline, isFalse);
    expect(result.otaSupported, isFalse);
    expect(result.changes, isEmpty);
    expect(File(out).existsSync(), isTrue);

    final json =
        jsonDecode(File(out).readAsStringSync()) as Map<String, dynamic>;
    expect(json['version'], 2);
    expect(json['files'], isA<List>());
    final categories = {
      for (final f in json['files'] as List) (f as Map)['category'] as String,
    };
    expect(categories.contains('flutter_dart'), isTrue);
    expect(categories.contains('flutter_assets'), isTrue);
    expect(categories.contains('android'), isTrue);
    expect(categories.contains('ios'), isTrue);
  });

  test(
    'includes dependency dart/assets and treats dep native as blocking',
    () async {
      final flutter = await makeApp(withDep: true);
      final out = p.join(tmp.path, 'snap.json');

      await checkOta(flutterDir: flutter.path, outPath: out);

      final snap =
          jsonDecode(File(out).readAsStringSync()) as Map<String, dynamic>;
      final paths = {
        for (final f in snap['files'] as List) (f as Map)['path'] as String,
      };
      expect(paths, contains('lib/main.dart'));
      expect(paths, contains('package:dep_pkg/lib/dep.dart'));
      expect(paths, contains('package:dep_pkg/assets/icon.png'));
      expect(paths, contains('package:dep_pkg/android/src/main/java/P.java'));

      File(
        p.join(tmp.path, 'dep_pkg', 'lib', 'dep.dart'),
      ).writeAsStringSync('class Dep { int x = 1; }');

      final dartResult = await checkOta(flutterDir: flutter.path, outPath: out);
      expect(dartResult.otaSupported, isTrue);
      expect(
        dartResult.patchableChanges.any(
          (c) => c.path == 'package:dep_pkg/lib/dep.dart',
        ),
        isTrue,
      );

      File(
        p.join(tmp.path, 'dep_pkg', 'android', 'src', 'main', 'java', 'P.java'),
      ).writeAsStringSync('class P { void x() {} }');

      final nativeResult = await checkOta(
        flutterDir: flutter.path,
        outPath: out,
      );
      expect(nativeResult.otaSupported, isFalse);
      expect(
        nativeResult.blockingChanges.any(
          (c) =>
              c.path.contains('package:dep_pkg/') &&
              c.category == 'flutter_native',
        ),
        isTrue,
      );
    },
  );

  test('no changes against baseline is not OTA supported', () async {
    final flutter = await makeApp();
    final android = p.join(tmp.path, 'android');
    final ios = p.join(tmp.path, 'ios');
    final out = p.join(tmp.path, 'snap.json');

    await checkOta(
      flutterDir: flutter.path,
      androidDir: android,
      iosDir: ios,
      outPath: out,
    );

    final result = await checkOta(
      flutterDir: flutter.path,
      androidDir: android,
      iosDir: ios,
      outPath: out,
      writeSnapshot: false,
    );

    expect(result.hasBaseline, isTrue);
    expect(result.hasChanges, isFalse);
    expect(result.otaSupported, isFalse);
  });

  test('dart/asset-only changes are OTA supported', () async {
    final flutter = await makeApp();
    final android = p.join(tmp.path, 'android');
    final ios = p.join(tmp.path, 'ios');
    final out = p.join(tmp.path, 'snap.json');

    await checkOta(
      flutterDir: flutter.path,
      androidDir: android,
      iosDir: ios,
      outPath: out,
    );

    File(
      p.join(flutter.path, 'lib', 'main.dart'),
    ).writeAsStringSync("void main() { print('x'); }");
    File(p.join(flutter.path, 'assets', 'a.png')).writeAsStringSync('asset-v2');

    final result = await checkOta(
      flutterDir: flutter.path,
      androidDir: android,
      iosDir: ios,
      outPath: out,
    );

    expect(result.hasBaseline, isTrue);
    expect(result.otaSupported, isTrue);
    expect(result.blockingChanges, isEmpty);
    expect(result.patchableChanges.length, greaterThanOrEqualTo(2));
    expect(
      result.patchableChanges.map((c) => c.category).toSet(),
      containsAll(['flutter_dart', 'flutter_assets']),
    );
  });

  test('android or ios or ohos changes are not OTA supported', () async {
    final flutter = await makeApp();
    final android = p.join(tmp.path, 'android');
    final ios = p.join(tmp.path, 'ios');
    final ohos = p.join(tmp.path, 'ohos');
    final out = p.join(tmp.path, 'snap.json');

    await checkOta(
      flutterDir: flutter.path,
      androidDir: android,
      iosDir: ios,
      ohosDir: ohos,
      outPath: out,
    );

    File(
      p.join(android, 'app', 'src', 'main', 'kotlin', 'MainActivity.kt'),
    ).writeAsStringSync('class MainActivityChanged');

    final androidResult = await checkOta(
      flutterDir: flutter.path,
      androidDir: android,
      iosDir: ios,
      ohosDir: ohos,
      outPath: out,
    );
    expect(androidResult.otaSupported, isFalse);
    expect(androidResult.blockingChanges, isNotEmpty);
    expect(androidResult.blockingChanges.first.category, 'android');

    // Reset baseline after write, then change iOS.
    File(
      p.join(ios, 'Runner', 'AppDelegate.swift'),
    ).writeAsStringSync('import Flutter\n// changed');

    final iosResult = await checkOta(
      flutterDir: flutter.path,
      androidDir: android,
      iosDir: ios,
      ohosDir: ohos,
      outPath: out,
    );
    expect(iosResult.otaSupported, isFalse);
    expect(
      iosResult.blockingChanges.any((c) => c.category == 'ios'),
      isTrue,
    );

    File(
      p.join(
        ohos,
        'entry',
        'src',
        'main',
        'ets',
        'entryability',
        'EntryAbility.ets',
      ),
    ).writeAsStringSync('export default class EntryAbility { /* changed */ }');

    final ohosResult = await checkOta(
      flutterDir: flutter.path,
      androidDir: android,
      iosDir: ios,
      ohosDir: ohos,
      outPath: out,
    );
    expect(ohosResult.otaSupported, isFalse);
    expect(
      ohosResult.blockingChanges.any((c) => c.category == 'ohos'),
      isTrue,
    );
  });

  test('--no-write compares without updating snapshot', () async {
    final flutter = await makeApp();
    final out = p.join(tmp.path, 'snap.json');

    await checkOta(flutterDir: flutter.path, outPath: out);
    final before = File(out).readAsStringSync();

    File(
      p.join(flutter.path, 'lib', 'main.dart'),
    ).writeAsStringSync("void main() { /* v2 */ }");

    final result = await checkOta(
      flutterDir: flutter.path,
      outPath: out,
      writeSnapshot: false,
    );

    expect(result.otaSupported, isTrue);
    expect(result.patchableChanges, isNotEmpty);
    expect(File(out).readAsStringSync(), before);
  });

  test('platform=android ignores ios/swift changes', () async {
    final flutter = await makeApp(withDep: true);
    final android = p.join(tmp.path, 'android');
    final ios = p.join(tmp.path, 'ios');
    final out = p.join(tmp.path, 'snap.json');

    // Add iOS plugin native under dep so unscoped scans would see it.
    File(
        p.join(tmp.path, 'dep_pkg', 'ios', 'Classes', 'Plugin.swift'),
      )
      ..createSync(recursive: true)
      ..writeAsStringSync('class Plugin {}');

    await checkOta(
      flutterDir: flutter.path,
      androidDir: android,
      iosDir: ios,
      outPath: out,
      platform: 'android',
    );

    // Change iOS app + Swift plugin — must not block Android OTA check.
    File(
      p.join(ios, 'Runner', 'AppDelegate.swift'),
    ).writeAsStringSync('import Flutter\n// ios changed');
    File(
      p.join(tmp.path, 'dep_pkg', 'ios', 'Classes', 'Plugin.swift'),
    ).writeAsStringSync('class Plugin { func x() {} }');

    final result = await checkOta(
      flutterDir: flutter.path,
      androidDir: android,
      iosDir: ios,
      outPath: out,
      platform: 'android',
      writeSnapshot: false,
    );

    expect(
      result.blockingChanges.any(
        (c) =>
            c.category == 'ios' ||
            c.path.contains('/ios/') ||
            c.path.endsWith('.swift'),
      ),
      isFalse,
      reason: 'Android-scoped check must not surface iOS/Swift changes',
    );
    expect(result.snapshot.files.any((f) => f.category == 'ios'), isFalse);
    expect(
      result.snapshot.files.any((f) => f.path.contains('/ios/')),
      isFalse,
    );
  });

  test('isOtaPathRelevantForPlatform classifies native paths', () {
    expect(
      isOtaPathRelevantForPlatform(
        category: 'ios',
        path: 'Runner/AppDelegate.swift',
        platform: 'android',
      ),
      isFalse,
    );
    expect(
      isOtaPathRelevantForPlatform(
        category: 'flutter_native',
        path: 'package:cam/ios/Sources/Cam.swift',
        platform: 'android',
      ),
      isFalse,
    );
    expect(
      isOtaPathRelevantForPlatform(
        category: 'flutter_native',
        path: 'package:cam/android/src/P.java',
        platform: 'android',
      ),
      isTrue,
    );
    expect(
      isOtaPathRelevantForPlatform(
        category: 'flutter_dart',
        path: 'lib/main.dart',
        platform: 'android',
      ),
      isTrue,
    );
    expect(
      isOtaPathRelevantForPlatform(
        category: 'ohos',
        path: 'entry/src/main/ets/EntryAbility.ets',
        platform: 'android',
      ),
      isFalse,
    );
    expect(
      isOtaPathRelevantForPlatform(
        category: 'flutter_native',
        path: 'package:cam/ohos/src/main/ets/Plugin.ets',
        platform: 'ohos',
      ),
      isTrue,
    );
    expect(
      isOtaPathRelevantForPlatform(
        category: 'flutter_native',
        path: 'package:cam/ohos/src/main/ets/Plugin.ets',
        platform: 'android',
      ),
      isFalse,
    );
  });

  test('platform=ohos scans host ets and ignores android/ios noise', () async {
    final flutter = await makeApp(withDep: true);
    final android = p.join(tmp.path, 'android');
    final ios = p.join(tmp.path, 'ios');
    final ohos = p.join(tmp.path, 'ohos');
    final out = p.join(tmp.path, 'snap.json');

    final baseline = await checkOta(
      flutterDir: flutter.path,
      androidDir: android,
      iosDir: ios,
      ohosDir: ohos,
      outPath: out,
      platform: 'ohos',
    );
    expect(baseline.snapshot.ohosDir, isNotNull);
    expect(baseline.snapshot.androidDir, isNull);
    expect(baseline.snapshot.iosDir, isNull);
    expect(baseline.snapshot.files.any((f) => f.category == 'ohos'), isTrue);
    expect(baseline.snapshot.files.any((f) => f.category == 'android'), isFalse);
    expect(baseline.snapshot.files.any((f) => f.category == 'ios'), isFalse);
    expect(
      baseline.snapshot.files.any(
        (f) => f.path.contains('package:dep_pkg/ohos/'),
      ),
      isTrue,
    );
    expect(
      baseline.snapshot.files.any(
        (f) => f.path.contains('package:dep_pkg/android/'),
      ),
      isFalse,
    );

    File(
      p.join(android, 'app', 'src', 'main', 'kotlin', 'MainActivity.kt'),
    ).writeAsStringSync('class MainActivityAndroidNoise');
    File(
      p.join(ios, 'Runner', 'AppDelegate.swift'),
    ).writeAsStringSync('import Flutter\n// ios noise');

    final noiseResult = await checkOta(
      flutterDir: flutter.path,
      androidDir: android,
      iosDir: ios,
      ohosDir: ohos,
      outPath: out,
      platform: 'ohos',
      writeSnapshot: false,
    );
    expect(
      noiseResult.blockingChanges.any(
        (c) => c.category == 'android' || c.category == 'ios',
      ),
      isFalse,
    );

    File(
      p.join(
        ohos,
        'entry',
        'src',
        'main',
        'ets',
        'entryability',
        'EntryAbility.ets',
      ),
    ).writeAsStringSync('export default class EntryAbility { /* ohos */ }');

    final ohosResult = await checkOta(
      flutterDir: flutter.path,
      androidDir: android,
      iosDir: ios,
      ohosDir: ohos,
      outPath: out,
      platform: 'ohos',
      writeSnapshot: false,
    );
    expect(ohosResult.otaSupported, isFalse);
    expect(
      ohosResult.blockingChanges.any((c) => c.category == 'ohos'),
      isTrue,
    );
  });

  test('unsupportedFilesToJson lists blocking changes only', () async {
    final flutter = await makeApp();
    final android = p.join(tmp.path, 'android');
    final ios = p.join(tmp.path, 'ios');
    final out = p.join(tmp.path, 'snap.json');
    final unsupportedOut = p.join(tmp.path, 'unsupported.json');

    await checkOta(
      flutterDir: flutter.path,
      androidDir: android,
      iosDir: ios,
      outPath: out,
    );

    File(
      p.join(android, 'app', 'src', 'main', 'kotlin', 'MainActivity.kt'),
    ).writeAsStringSync('class MainActivityChanged');
    File(
      p.join(flutter.path, 'lib', 'main.dart'),
    ).writeAsStringSync("void main() { print('also dart'); }");

    final result = await checkOta(
      flutterDir: flutter.path,
      androidDir: android,
      iosDir: ios,
      outPath: out,
    );

    expect(result.otaSupported, isFalse);
    expect(result.blockingChanges, isNotEmpty);
    expect(result.patchableChanges, isNotEmpty);

    final payload = result.unsupportedFilesToJson();
    expect(payload['ota_supported'], isFalse);
    expect(payload['blocking_change_count'], result.blockingChanges.length);
    final files = payload['unsupported_files'] as List;
    expect(files, hasLength(result.blockingChanges.length));
    expect(
      files.every((f) => (f as Map)['ota_patchable'] == false),
      isTrue,
    );
    expect(
      files.any((f) => (f as Map)['category'] == 'android'),
      isTrue,
    );
    expect(
      files.any((f) => (f as Map)['category'] == 'flutter_dart'),
      isFalse,
    );

    writeUnsupportedFilesJson(result, unsupportedOut);
    expect(File(unsupportedOut).existsSync(), isTrue);
    final written = jsonDecode(File(unsupportedOut).readAsStringSync()) as Map;
    expect(written['blocking_change_count'], result.blockingChanges.length);
  });

  test('unsupportedFilesToJson is empty when no blockers', () async {
    final flutter = await makeApp();
    final out = p.join(tmp.path, 'snap.json');

    await checkOta(flutterDir: flutter.path, outPath: out);
    File(
      p.join(flutter.path, 'lib', 'main.dart'),
    ).writeAsStringSync("void main() { /* v2 */ }");

    final result = await checkOta(flutterDir: flutter.path, outPath: out);
    expect(result.otaSupported, isTrue);

    final payload = result.unsupportedFilesToJson();
    expect(payload['ota_supported'], isTrue);
    expect(payload['blocking_change_count'], 0);
    expect(payload['unsupported_files'], isEmpty);
  });

  test('supportedFilesToJson lists patchable changes only', () async {
    final flutter = await makeApp();
    final android = p.join(tmp.path, 'android');
    final ios = p.join(tmp.path, 'ios');
    final out = p.join(tmp.path, 'snap.json');
    final supportedOut = p.join(tmp.path, 'supported.json');

    await checkOta(
      flutterDir: flutter.path,
      androidDir: android,
      iosDir: ios,
      outPath: out,
    );

    File(
      p.join(android, 'app', 'src', 'main', 'kotlin', 'MainActivity.kt'),
    ).writeAsStringSync('class MainActivityChanged');
    File(
      p.join(flutter.path, 'lib', 'main.dart'),
    ).writeAsStringSync("void main() { print('also dart'); }");

    final result = await checkOta(
      flutterDir: flutter.path,
      androidDir: android,
      iosDir: ios,
      outPath: out,
    );

    expect(result.otaSupported, isFalse);
    expect(result.blockingChanges, isNotEmpty);
    expect(result.patchableChanges, isNotEmpty);

    final payload = result.supportedFilesToJson();
    expect(payload['ota_supported'], isFalse);
    expect(payload['patchable_change_count'], result.patchableChanges.length);
    expect(payload['asset_change_count'], result.assetChanges.length);
    final files = payload['supported_files'] as List;
    expect(files, hasLength(result.patchableChanges.length));
    expect(
      files.every((f) => (f as Map)['ota_patchable'] == true),
      isTrue,
    );
    expect(
      files.any((f) => (f as Map)['category'] == 'flutter_dart'),
      isTrue,
    );
    expect(
      files.any((f) => (f as Map)['category'] == 'android'),
      isFalse,
    );

    writeSupportedFilesJson(result, supportedOut);
    expect(File(supportedOut).existsSync(), isTrue);
    final written = jsonDecode(File(supportedOut).readAsStringSync()) as Map;
    expect(written['patchable_change_count'], result.patchableChanges.length);
  });

  test('supportedFilesToJson is empty when only blockers', () async {
    final flutter = await makeApp();
    final android = p.join(tmp.path, 'android');
    final out = p.join(tmp.path, 'snap.json');

    await checkOta(
      flutterDir: flutter.path,
      androidDir: android,
      outPath: out,
    );
    File(
      p.join(android, 'app', 'src', 'main', 'kotlin', 'MainActivity.kt'),
    ).writeAsStringSync('class MainActivityChanged');

    final result = await checkOta(
      flutterDir: flutter.path,
      androidDir: android,
      outPath: out,
    );
    expect(result.otaSupported, isFalse);
    expect(result.patchableChanges, isEmpty);

    final payload = result.supportedFilesToJson();
    expect(payload['ota_supported'], isFalse);
    expect(payload['patchable_change_count'], 0);
    expect(payload['supported_files'], isEmpty);
    expect(payload['asset_changes'], isEmpty);
  });

  test('resourcesToJson includes full inventory and diffs', () async {
    final flutter = await makeApp();
    final out = p.join(tmp.path, 'snap.json');
    final resourcesOut = p.join(tmp.path, 'resources.json');

    await checkOta(flutterDir: flutter.path, outPath: out);
    File(p.join(flutter.path, 'assets', 'a.png')).writeAsStringSync('asset-v2');

    final resources = [
      {
        'package': 'demo',
        'package_hash': null,
        'path': 'assets/a.png',
        'size': 8,
        'hash': 'abc',
      },
    ];
    final assetChanges = [
      {
        'package': 'demo',
        'path': 'assets/a.png',
        'change': 'update',
        'hash': 'abc',
        'size': 8,
      },
    ];
    final unsupported = [
      {
        'package': 'demo',
        'path': 'fonts/x.ttf',
        'change': 'update',
        'hash': 'def',
        'size': 1,
      },
    ];

    final result = await checkOta(
      flutterDir: flutter.path,
      outPath: out,
      resources: resources,
      assetChanges: assetChanges,
      unsupportedAssetChanges: unsupported,
    );

    final payload = result.resourcesToJson();
    expect(payload['ota_supported'], isFalse);
    expect(payload['resource_count'], 1);
    expect(payload['resources'], resources);
    expect(payload['asset_change_count'], 1);
    expect(payload['asset_changes'], assetChanges);
    expect(payload['unsupported_asset_change_count'], 1);
    expect(payload['unsupported_asset_changes'], unsupported);

    writeResourcesJson(result, resourcesOut);
    expect(File(resourcesOut).existsSync(), isTrue);
    final written = jsonDecode(File(resourcesOut).readAsStringSync()) as Map;
    expect(written['resource_count'], 1);
    expect(written['resources'], isA<List>());
  });
}
