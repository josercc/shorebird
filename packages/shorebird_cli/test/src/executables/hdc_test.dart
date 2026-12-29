import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/executables/executables.dart';
import 'package:shorebird_cli/src/shorebird_process.dart';
import 'package:test/test.dart';

import '../mocks.dart';

class _FixedHdc extends Hdc {
  _FixedHdc([this.fixedPath = '/path/to/hdc']);

  final String? fixedPath;

  @override
  String? resolveHdcPath() => fixedPath;
}

void main() {
  group(Hdc, () {
    const hdcPath = '/path/to/hdc';

    late ShorebirdProcess process;
    late Hdc hdc;

    R runWithOverrides<R>(R Function() body) {
      return runScoped(
        body,
        values: {
          processRef.overrideWith(() => process),
        },
      );
    }

    setUp(() {
      process = MockShorebirdProcess();
      hdc = _FixedHdc(hdcPath);

      when(() => process.run(any(), any())).thenAnswer(
        (_) async =>
            const ShorebirdProcessResult(exitCode: 0, stdout: '', stderr: ''),
      );
    });

    group('listDevices', () {
      test('parses devices from hdc list targets -v', () async {
        when(() => process.run(any(), any())).thenAnswer(
          (_) async => const ShorebirdProcessResult(
            exitCode: 0,
            stdout: '''
FMR0223B09023648		USB	Connected	localhost
127.0.0.1:5555		TCP	Connected	localhost
[Empty]
''',
            stderr: '',
          ),
        );

        final devices = await runWithOverrides(hdc.listDevices);
        expect(devices, hasLength(2));
        expect(devices[0].id, 'FMR0223B09023648');
        expect(devices[0].transport, 'USB');
        expect(devices[0].state, 'Connected');
        expect(devices[0].displayName, 'FMR0223B09023648 (USB, Connected)');
        expect(devices[1].id, '127.0.0.1:5555');
        verify(
          () => process.run(hdcPath, ['list', 'targets', '-v']),
        ).called(1);
      });

      test('throws when hdc fails', () async {
        when(() => process.run(any(), any())).thenAnswer(
          (_) async => const ShorebirdProcessResult(
            exitCode: 1,
            stdout: '',
            stderr: 'boom',
          ),
        );
        await expectLater(
          () => runWithOverrides(hdc.listDevices),
          throwsA(
            isA<Exception>().having(
              (e) => e.toString(),
              'exception()',
              contains('Unable to list devices: boom'),
            ),
          ),
        );
      });

      test('throws when hdc is not located', () async {
        hdc = _FixedHdc(null);
        await expectLater(
          () => runWithOverrides(hdc.listDevices),
          throwsA(
            isA<Exception>().having(
              (e) => e.toString(),
              'exception()',
              contains('Unable to locate hdc'),
            ),
          ),
        );
      });
    });

    group('installApp', () {
      const packagePath = '/tmp/app.app';

      test('completes when process exits with 0', () async {
        await expectLater(
          runWithOverrides(
            () => hdc.installApp(packagePath: packagePath),
          ),
          completes,
        );
        verify(
          () => process.run(hdcPath, ['install', '-r', packagePath]),
        ).called(1);
      });

      test('forwards deviceId when provided', () async {
        const deviceId = 'device-1';
        await expectLater(
          runWithOverrides(
            () => hdc.installApp(packagePath: packagePath, deviceId: deviceId),
          ),
          completes,
        );
        verify(
          () => process.run(
            hdcPath,
            ['-t', deviceId, 'install', '-r', packagePath],
          ),
        ).called(1);
      });

      test('throws when process exits with non-zero exit code', () async {
        when(() => process.run(any(), any())).thenAnswer(
          (_) async => const ShorebirdProcessResult(
            exitCode: 1,
            stdout: '',
            stderr: 'oops',
          ),
        );
        await expectLater(
          () => runWithOverrides(
            () => hdc.installApp(packagePath: packagePath),
          ),
          throwsA(
            isA<Exception>().having(
              (e) => e.toString(),
              'exception()',
              contains('Unable to install package: oops'),
            ),
          ),
        );
      });

      test('throws when hdc exits 0 but stdout reports signature failure',
          () async {
        when(() => process.run(any(), any())).thenAnswer(
          (_) async => const ShorebirdProcessResult(
            exitCode: 0,
            stdout:
                '[Info]App install path:/tmp/app.app msg:error: failed to '
                'install bundle. code:9568448 error: verify app signature '
                'failed.\nAppMod finish',
            stderr: '',
          ),
        );
        await expectLater(
          () => runWithOverrides(
            () => hdc.installApp(packagePath: packagePath),
          ),
          throwsA(
            isA<Exception>().having(
              (e) => e.toString(),
              'exception()',
              contains('verify app signature failed'),
            ),
          ),
        );
      });

      test('completes when stdout reports install successfully', () async {
        when(() => process.run(any(), any())).thenAnswer(
          (_) async => const ShorebirdProcessResult(
            exitCode: 0,
            stdout:
                '[Info]App install path:/tmp/app.app '
                'msg:install bundle successfully.\nAppMod finish',
            stderr: '',
          ),
        );
        await expectLater(
          runWithOverrides(
            () => hdc.installApp(packagePath: packagePath),
          ),
          completes,
        );
      });
    });

    group('uninstallApp', () {
      const bundleName = 'com.example.app';

      test('ignores not-installed failures', () async {
        when(() => process.run(any(), any())).thenAnswer(
          (_) async => const ShorebirdProcessResult(
            exitCode: 1,
            stdout: '',
            stderr: 'error: not installed',
          ),
        );
        await expectLater(
          runWithOverrides(
            () => hdc.uninstallApp(bundleName: bundleName),
          ),
          completes,
        );
      });

      test('throws on unexpected failures', () async {
        when(() => process.run(any(), any())).thenAnswer(
          (_) async => const ShorebirdProcessResult(
            exitCode: 1,
            stdout: '',
            stderr: 'permission denied',
          ),
        );
        await expectLater(
          () => runWithOverrides(
            () => hdc.uninstallApp(bundleName: bundleName),
          ),
          throwsA(
            isA<Exception>().having(
              (e) => e.toString(),
              'exception()',
              contains('Unable to uninstall $bundleName'),
            ),
          ),
        );
      });
    });

    group('startApp', () {
      test('invokes aa start with ability and bundle', () async {
        await expectLater(
          runWithOverrides(
            () => hdc.startApp(
              bundleName: 'com.example.app',
              ability: 'EntryAbility',
              deviceId: 'dev',
            ),
          ),
          completes,
        );
        verify(
          () => process.run(
            hdcPath,
            [
              '-t',
              'dev',
              'shell',
              'aa',
              'start',
              '-a',
              'EntryAbility',
              '-b',
              'com.example.app',
            ],
          ),
        ).called(1);
      });
    });

    group('forceStop', () {
      test('invokes aa force-stop', () async {
        await expectLater(
          runWithOverrides(
            () => hdc.forceStop(bundleName: 'com.example.app'),
          ),
          completes,
        );
        verify(
          () => process.run(
            hdcPath,
            ['shell', 'aa', 'force-stop', 'com.example.app'],
          ),
        ).called(1);
      });
    });

    group('readPackageInfo', () {
      test('reads bundleName and mainAbility from pack.info', () {
        final tempDir = Directory.systemTemp.createTempSync();
        addTearDown(() => tempDir.deleteSync(recursive: true));

        final packInfo = jsonEncode({
          'summary': {
            'app': {'bundleName': 'com.example.ohos'},
            'modules': [
              {
                'mainAbility': 'EntryAbility',
                'abilities': [
                  {'name': 'EntryAbility'},
                ],
              },
            ],
          },
        });
        final bytes = utf8.encode(packInfo);
        final archive = Archive()
          ..addFile(ArchiveFile('pack.info', bytes.length, bytes));
        final encoded = ZipEncoder().encode(archive);
        final appFile = File(p.join(tempDir.path, 'sample.app'))
          ..writeAsBytesSync(Uint8List.fromList(encoded));

        final info = Hdc.readPackageInfo(appFile);
        expect(info.bundleName, 'com.example.ohos');
        expect(info.mainAbility, 'EntryAbility');
      });

      test('throws when pack.info is missing', () {
        final tempDir = Directory.systemTemp.createTempSync();
        addTearDown(() => tempDir.deleteSync(recursive: true));
        final archive = Archive()
          ..addFile(ArchiveFile('readme.txt', 4, utf8.encode('hi\n')));
        final encoded = ZipEncoder().encode(archive);
        final appFile = File(p.join(tempDir.path, 'bad.app'))
          ..writeAsBytesSync(Uint8List.fromList(encoded));

        expect(
          () => Hdc.readPackageInfo(appFile),
          throwsA(
            isA<Exception>().having(
              (e) => e.toString(),
              'exception()',
              contains('pack.info missing'),
            ),
          ),
        );
      });
    });
  });
}
