import 'package:shorebird_cli/src/ohos/ohos_engine_catalog.dart';
import 'package:test/test.dart';

void main() {
  group('OhosEngineCatalog.restoreOhosPlusBuildMetadata', () {
    test('keeps +ohos build metadata intact', () {
      expect(
        OhosEngineCatalog.restoreOhosPlusBuildMetadata('3.41.9+ohos-1.0.4'),
        '3.41.9+ohos-1.0.4',
      );
      expect(
        OhosEngineCatalog.restoreOhosPlusBuildMetadata(
          '3.41.9+ohos-1.0.4-hotfix',
        ),
        '3.41.9+ohos-1.0.4-hotfix',
      );
    });

    test('restores form-urlencoded + → space corruption', () {
      expect(
        OhosEngineCatalog.restoreOhosPlusBuildMetadata('3.41.9 ohos-1.0.4'),
        '3.41.9+ohos-1.0.4',
      );
      expect(
        OhosEngineCatalog.restoreOhosPlusBuildMetadata(
          '3.41.9 ohos-1.0.4-hotfix',
        ),
        '3.41.9+ohos-1.0.4-hotfix',
      );
    });

    test('leaves unrelated labels alone', () {
      expect(
        OhosEngineCatalog.restoreOhosPlusBuildMetadata('3.41.9'),
        '3.41.9',
      );
      expect(
        OhosEngineCatalog.restoreOhosPlusBuildMetadata('3.41.9-ohos-1.0.1'),
        '3.41.9-ohos-1.0.1',
      );
    });
  });
}
