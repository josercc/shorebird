import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/artifact_manager.dart';
import 'package:shorebird_cli/src/checksum_checker.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/ohos/ohos_flutter.dart';
import 'package:shorebird_cli/src/shorebird_process.dart';
import 'package:test/test.dart';

import '../mocks.dart';

void main() {
  group('OhosFlutter.installLocalEngine', () {
    late Directory flutterRoot;
    late Directory abDyn;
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

    setUp(() {
      flutterRoot = Directory.systemTemp.createTempSync('ohos_local_sdk_');
      abDyn = Directory.systemTemp.createTempSync('ohos_ab_dyn_');
      logger = MockShorebirdLogger();
      process = MockShorebirdProcess();
      artifactManager = MockArtifactManager();
      checksumChecker = MockChecksumChecker();
      ohosFlutter = OhosFlutter();

      when(() => logger.info(any())).thenReturn(null);
      when(() => logger.detail(any())).thenReturn(null);
      when(() => logger.warn(any())).thenReturn(null);
      when(
        () => process.run(
          'git',
          any(),
          useVendedFlutter: false,
        ),
      ).thenAnswer(
        (_) async => const ShorebirdProcessResult(
          exitCode: 0,
          stdout: 'c9424ec92c5939cb1875a2ccabb02d5c7566d92f\n',
          stderr: '',
        ),
      );
    });

    tearDown(() {
      if (flutterRoot.existsSync()) flutterRoot.deleteSync(recursive: true);
      if (abDyn.existsSync()) abDyn.deleteSync(recursive: true);
    });

    test('overlays ab_dyn libflutter + gen_snapshot and rewires HAR', () async {
      const communityRev = 'c9424ec92c5939cb1875a2ccabb02d5c7566d92f';
      File(p.join(flutterRoot.path, 'bin', 'internal', 'engine.ohos.version'))
        ..createSync(recursive: true)
        ..writeAsStringSync('$communityRev\n');

      final cacheDir = Directory(
        p.join(
          flutterRoot.path,
          'bin',
          'cache',
          'artifacts',
          'engine',
          'ohos-arm64-release',
        ),
      )..createSync(recursive: true);
      final communitySo = Uint8List.fromList(utf8.encode('community-so'));
      _writeNativeHar(
        File(p.join(cacheDir.path, 'arm64_v8a_release.har')),
        communitySo,
      );
      // Shared Product snapshot hash so assertGenSnapshotMatchesLibflutter
      // (python3) passes after overlay.
      const snap = '6c251e9b677e69a315c9feecc708a3ba';
      final soWithSnap = Uint8List.fromList(
        utf8.encode('DartHotfix_PrepareEx-$snap-local'),
      );
      File(p.join(abDyn.path, 'libflutter.so'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(soWithSnap);
      File(p.join(abDyn.path, 'clang_arm64', 'gen_snapshot'))
        ..createSync(recursive: true)
        ..writeAsStringSync('host-tool-$snap');

      final result = await runWithOverrides(
        () => ohosFlutter.installLocalEngine(
          localEnginePath: abDyn.path,
          flutterRoot: flutterRoot,
        ),
      );

      expect(result.status, OhosEngineSyncStatus.updated);
      final expectedRev = sha256.convert(soWithSnap).toString();
      expect(result.pin?.engineRev, expectedRev);
      expect(
        File(p.join(cacheDir.path, '.engine_rev')).readAsStringSync().trim(),
        expectedRev,
      );
      expect(
        File(p.join(cacheDir.path, 'libflutter.so')).readAsBytesSync(),
        soWithSnap,
      );
      expect(
        File(p.join(cacheDir.path, 'darwin-x64', 'gen_snapshot'))
            .readAsStringSync(),
        'host-tool-$snap',
      );
      final harSo = _readLibflutterFromHar(
        File(p.join(cacheDir.path, 'arm64_v8a_release.har')),
      );
      expect(harSo, equals(soWithSnap));
      verify(
        () => logger.info(any(that: contains('Installed local OHOS engine'))),
      ).called(1);
    });

    test('rejects libflutter without DartHotfix_PrepareEx', () async {
      File(p.join(abDyn.path, 'libflutter.so'))
        ..createSync(recursive: true)
        ..writeAsStringSync('community-only-so');

      expect(
        () => runWithOverrides(
          () => ohosFlutter.installLocalEngine(
            localEnginePath: abDyn.path,
            flutterRoot: flutterRoot,
          ),
        ),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('DartHotfix_PrepareEx'),
          ),
        ),
      );
    });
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
