import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/ohos/ohos_build.dart';
import 'package:test/test.dart';

void main() {
  group('OhosBuildConfig.resolveBundleName', () {
    late Directory project;

    setUp(() {
      project = Directory.systemTemp.createTempSync('ohos_bundle_');
    });

    tearDown(() {
      if (project.existsSync()) {
        project.deleteSync(recursive: true);
      }
    });

    test('prefers explicit override', () {
      expect(
        OhosBuildConfig.resolveBundleName(
          projectRoot: project,
          explicit: 'com.explicit.app',
        ),
        equals('com.explicit.app'),
      );
    });

    test('infers from ohos/**/app.json5 and ignores shorebird.yaml', () {
      final appJson = File(
        p.join(project.path, 'ohos', 'entry', 'src', 'main', 'app.json5'),
      )..createSync(recursive: true);
      appJson.writeAsStringSync('''
{
  "app": {
    "bundleName": "com.from.appjson.hm"
  }
}
''');
      // Top-level ohos path (android/ios parity); bundleName still from
      // app.json5, not from yaml keys.
      File(p.join(project.path, 'shorebird.yaml')).writeAsStringSync('''
app_id: test
ohos: ./ohos
''');

      expect(
        OhosBuildConfig.resolveBundleName(projectRoot: project),
        equals('com.from.appjson.hm'),
      );
    });

    test('infers from external ohos project directory', () {
      final external = Directory(p.join(project.path, 'external_ohos'))
        ..createSync();
      final appJson = File(
        p.join(external.path, 'AppScope', 'app.json5'),
      )..createSync(recursive: true);
      appJson.writeAsStringSync('''
{
  "app": {
    "bundleName": "com.external.hm"
  }
}
''');

      expect(
        OhosBuildConfig.resolveBundleName(
          projectRoot: project,
          ohosProject: external,
        ),
        equals('com.external.hm'),
      );
    });

    test('returns null when nothing is available', () {
      expect(
        OhosBuildConfig.resolveBundleName(projectRoot: project),
        isNull,
      );
    });
  });
}
