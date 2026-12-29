import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/artifact_manager.dart';
import 'package:shorebird_cli/src/checksum_checker.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/ohos/ohos_flutter.dart';
import 'package:shorebird_cli/src/ohos/ohos_flutter_pin.dart';
import 'package:shorebird_cli/src/shorebird_process.dart';
import 'package:test/test.dart';

import '../mocks.dart';

void main() {
  group('OhosFlutter engine.ohos.version hygiene', () {
    const communityRev = 'c9424ec92c5939cb1875a2ccabb02d5c7566d92f';
    const hotfixRev =
        '5d4adde6db4014fd007b3a7836f7d93256d799a04be1b332153b5f76ffd4234e';

    late Directory flutterRoot;
    late ShorebirdLogger logger;
    late ShorebirdProcess process;
    late ArtifactManager artifactManager;
    late ChecksumChecker checksumChecker;
    late OhosFlutter ohosFlutter;

    R runWithOverrides<R>(R Function() body) {
      return runScoped(
        body,
        values: {
          loggerRef.overrideWith(() => logger),
          processRef.overrideWith(() => process),
          artifactManagerRef.overrideWith(() => artifactManager),
          checksumCheckerRef.overrideWith(() => checksumChecker),
        },
      );
    }

    setUpAll(() {
      registerFallbackValue(Uri.parse('https://example.com'));
      registerFallbackValue(Directory(''));
      registerFallbackValue(File(''));
    });

    setUp(() {
      flutterRoot = Directory.systemTemp.createTempSync('ohos_flutter_rev_');
      logger = MockShorebirdLogger();
      process = MockShorebirdProcess();
      artifactManager = MockArtifactManager();
      checksumChecker = MockChecksumChecker();
      ohosFlutter = OhosFlutter();

      when(() => logger.info(any())).thenReturn(null);
      when(() => logger.detail(any())).thenReturn(null);
      when(() => logger.warn(any())).thenReturn(null);
    });

    tearDown(() {
      if (flutterRoot.existsSync()) {
        flutterRoot.deleteSync(recursive: true);
      }
    });

    File versionFile() => File(
          p.join(flutterRoot.path, 'bin', 'internal', 'engine.ohos.version'),
        );

    File engineRevFile() => File(
          p.join(
            flutterRoot.path,
            'bin',
            'cache',
            'artifacts',
            'engine',
            'ohos-arm64-release',
            '.engine_rev',
          ),
        );

    test(
      'restoreCommunityEngineOhosVersion undoes hotfix overwrite',
      () async {
        versionFile()
          ..parent.createSync(recursive: true)
          ..writeAsStringSync('$hotfixRev\n');
        engineRevFile()
          ..parent.createSync(recursive: true)
          ..writeAsStringSync('$hotfixRev\n');
        File(p.join(flutterRoot.path, 'bin', 'cache', 'engine.ohos.stamp'))
          ..parent.createSync(recursive: true)
          ..writeAsStringSync('$hotfixRev\n');
        File(p.join(flutterRoot.path, 'bin', 'cache', 'engine-dart-sdk.stamp'))
            .writeAsStringSync('$hotfixRev\n');

        when(
          () => process.run(
            'git',
            any(),
            useVendedFlutter: false,
          ),
        ).thenAnswer(
          (_) async => const ShorebirdProcessResult(
            exitCode: 0,
            stdout: '$communityRev\n',
            stderr: '',
          ),
        );

        await runWithOverrides(
          () => ohosFlutter.restoreCommunityEngineOhosVersion(flutterRoot),
        );

        expect(versionFile().readAsStringSync().trim(), communityRev);
        expect(engineRevFile().readAsStringSync().trim(), hotfixRev);
        expect(
          File(
            p.join(flutterRoot.path, 'bin', 'cache', 'engine.ohos.stamp'),
          ).existsSync(),
          isFalse,
        );
        expect(
          File(
            p.join(flutterRoot.path, 'bin', 'cache', 'engine-dart-sdk.stamp'),
          ).existsSync(),
          isFalse,
        );
        verify(
          () => logger.info(any(that: contains('Restored community'))),
        ).called(1);
      },
    );

    test(
      'installEngine writes .engine_rev and leaves community version intact',
      () async {
        versionFile()
          ..parent.createSync(recursive: true)
          ..writeAsStringSync('$communityRev\n');

        final zipFile = File(
          p.join(
            Directory.systemTemp.createTempSync('ohos_engine_zip_').path,
            'ohos-arm64-release.zip',
          ),
        )..writeAsBytesSync(const [0]);

        when(
          () => artifactManager.downloadWithProgressUpdates(
            any(),
            message: any(named: 'message'),
          ),
        ).thenAnswer((_) async => zipFile);
        final communitySo = Uint8List.fromList(
          utf8.encode('community-engine-bytes'),
        );
        final hotfixSo = Uint8List.fromList(
          utf8.encode('hotfix-engine-bytes-DartHotfix_PrepareEx'),
        );

        when(
          () => artifactManager.extractZip(
            zipFile: any(named: 'zipFile'),
            outputDirectory: any(named: 'outputDirectory'),
          ),
        ).thenAnswer((invocation) async {
          final out =
              invocation.namedArguments[#outputDirectory] as Directory;
          File(p.join(out.path, 'libflutter.so'))
            ..createSync(recursive: true)
            ..writeAsBytesSync(hotfixSo);
          // Simulate CDN zip: community HAR next to hotfix loose so.
          _writeNativeHar(
            File(p.join(out.path, 'arm64_v8a_release.har')),
            communitySo,
          );
        });
        when(() => checksumChecker.checkFile(any(), any())).thenReturn(true);
        when(
          () => process.run(
            'git',
            any(),
            useVendedFlutter: false,
          ),
        ).thenAnswer(
          (_) async => const ShorebirdProcessResult(
            exitCode: 0,
            stdout: '$communityRev\n',
            stderr: '',
          ),
        );

        const pin = OhosFlutterPin(
          pinId: '3.41.9',
          flutterVersion: '3.41.9+ohos-1.0.4-hotfix',
          communityTag: '3.41.9+ohos-1.0.4',
          engineRev: hotfixRev,
          artifactPath: 'ohos-engine/$hotfixRev/ohos-arm64-release.zip',
          zipSha256: 'dummy',
        );

        await runWithOverrides(
          () => ohosFlutter.installEngine(
            pin: pin,
            flutterRoot: flutterRoot,
            force: true,
          ),
        );

        expect(versionFile().readAsStringSync().trim(), communityRev);
        expect(engineRevFile().readAsStringSync().trim(), hotfixRev);
        final installedSo = File(
          p.join(
            flutterRoot.path,
            'bin',
            'cache',
            'artifacts',
            'engine',
            'ohos-arm64-release',
            'libflutter.so',
          ),
        );
        expect(installedSo.existsSync(), isTrue);
        final harSo = _readLibflutterFromHar(
          File(
            p.join(
              flutterRoot.path,
              'bin',
              'cache',
              'artifacts',
              'engine',
              'ohos-arm64-release',
              'arm64_v8a_release.har',
            ),
          ),
        );
        expect(harSo, equals(hotfixSo));
        verify(
          () => logger.info(any(that: contains('Wired hotfix libflutter.so'))),
        ).called(1);
      },
    );
  });
}

void _writeNativeHar(File harFile, List<int> soBytes) {
  final archive = Archive()
    ..add(
      ArchiveFile(
        'package/libs/arm64-v8a/libflutter.so',
        soBytes.length,
        soBytes,
      ),
    );
  final tar = TarEncoder().encode(archive);
  final gz = GZipEncoder().encode(tar);
  harFile
    ..createSync(recursive: true)
    ..writeAsBytesSync(gz);
}

Uint8List _readLibflutterFromHar(File harFile) {
  final tarBytes = GZipDecoder().decodeBytes(harFile.readAsBytesSync());
  final archive = TarDecoder().decodeBytes(tarBytes);
  for (final entry in archive) {
    if (p.basename(entry.name) == 'libflutter.so') {
      return entry.content;
    }
  }
  throw StateError('libflutter.so missing in ${harFile.path}');
}
