import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/ohos/ohos_flutter.dart';
import 'package:test/test.dart';

void main() {
  group('OhosFlutter.isHostDartSdkReady', () {
    late Directory flutterRoot;

    setUp(() {
      flutterRoot = Directory.systemTemp.createTempSync('ohos_dart_sdk_');
    });

    tearDown(() {
      if (flutterRoot.existsSync()) {
        flutterRoot.deleteSync(recursive: true);
      }
    });

    File dartBin() {
      final name = Platform.isWindows ? 'dart.exe' : 'dart';
      return File(
        p.join(flutterRoot.path, 'bin', 'cache', 'dart-sdk', 'bin', name),
      );
    }

    File ohosStamp() => File(
          p.join(flutterRoot.path, 'bin', 'cache', 'engine.ohos.stamp'),
        );

    File dartStamp() => File(
          p.join(flutterRoot.path, 'bin', 'cache', 'engine-dart-sdk.stamp'),
        );

    test('false when dart binary missing', () {
      expect(OhosFlutter.isHostDartSdkReady(flutterRoot), isFalse);
    });

    test('false when stamps missing', () {
      dartBin()
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('');
      expect(OhosFlutter.isHostDartSdkReady(flutterRoot), isFalse);
    });

    test('false when stamp hashes diverge', () {
      dartBin()
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('');
      ohosStamp()
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('aaa\n');
      dartStamp().writeAsStringSync('bbb\n');
      expect(OhosFlutter.isHostDartSdkReady(flutterRoot), isFalse);
    });

    test('true when dart binary and matching stamps exist', () {
      dartBin()
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('');
      ohosStamp()
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('c9424ec92c5939cb1875a2ccabb02d5c7566d92f\n');
      dartStamp().writeAsStringSync(
        'c9424ec92c5939cb1875a2ccabb02d5c7566d92f\n',
      );
      expect(OhosFlutter.isHostDartSdkReady(flutterRoot), isTrue);
    });
  });
}
