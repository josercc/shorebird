import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/toolchain/flutterpatch_rc.dart';
import 'package:test/test.dart';

void main() {
  group(FlutterpatchRc, () {
    test('round-trips JSON with flutter and ohos pins', () {
      const rc = FlutterpatchRc(
        flutter: '3.27.4',
        flutterRevision: 'abc123',
        ohos: FlutterpatchRcOhos(
          flutter: '3.41.9+ohos-1.0.4-hotfix',
          engineRevision: 'deadbeef',
        ),
      );

      final restored = FlutterpatchRc.fromJson(rc.toJson());
      expect(restored.flutter, equals('3.27.4'));
      expect(restored.flutterRevision, equals('abc123'));
      expect(restored.ohos?.flutter, equals('3.41.9+ohos-1.0.4-hotfix'));
      expect(restored.ohos?.engineRevision, equals('deadbeef'));
    });

    test('omits empty ohos from JSON', () {
      const rc = FlutterpatchRc(flutter: '3.27.4');
      expect(rc.toJson().containsKey('ohos'), isFalse);
    });
  });

  group(FlutterpatchRcStore, () {
    late Directory tempDir;
    late FlutterpatchRcStore store;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('flutterpatch_rc_');
      store = FlutterpatchRcStore();
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('write and load round-trip from project root', () {
      File(p.join(tempDir.path, 'pubspec.yaml')).writeAsStringSync('name: x\n');
      store.write(
        projectRoot: tempDir,
        rc: const FlutterpatchRc(
          flutter: '3.27.4',
          flutterRevision: 'rev1',
          ohos: FlutterpatchRcOhos(flutter: '3.41.9'),
        ),
      );

      final nested = Directory(p.join(tempDir.path, 'lib'))..createSync();
      final loaded = store.load(cwd: nested);
      expect(loaded.flutter, equals('3.27.4'));
      expect(loaded.flutterRevision, equals('rev1'));
      expect(loaded.ohos?.flutter, equals('3.41.9'));
    });

    test('resolveWritableProjectRoot prefers pubspec when cwd set', () {
      File(p.join(tempDir.path, 'pubspec.yaml')).writeAsStringSync('name: x\n');
      File(p.join(tempDir.path, 'shorebird.yaml')).writeAsStringSync(
        'app_id: test\n',
      );
      final nested = Directory(p.join(tempDir.path, 'ohos'))..createSync();
      final root = store.resolveWritableProjectRoot(cwd: nested);
      expect(root?.path, equals(tempDir.path));
    });

    test('ensureSdkSymlink creates .flutterpatch link', () {
      final sdk = Directory(p.join(tempDir.path, 'sdk'))..createSync();
      store.ensureSdkSymlink(
        projectRoot: tempDir,
        sdkRoot: sdk,
        linkName: 'flutter_sdk',
      );
      final link = Link(p.join(tempDir.path, '.flutterpatch', 'flutter_sdk'));
      expect(link.existsSync(), isTrue);
      expect(
        Directory(link.targetSync()).absolute.path,
        equals(sdk.absolute.path),
      );
    });
  });
}
