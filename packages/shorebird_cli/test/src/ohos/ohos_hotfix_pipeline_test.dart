import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/ohos/ohos_hotfix_pipeline.dart';
import 'package:test/test.dart';

void main() {
  group(OhosHotfixPipeline, () {
    test('resolveToolRoot finds packages/shorebird_cli/tool/ohos_hotfix', () {
      final root = OhosHotfixPipeline.resolveToolRoot();
      expect(root, isNotNull);
      expect(
        File(p.join(root!.path, 'run_pipeline.py')).existsSync(),
        isTrue,
      );
      expect(
        File(p.join(root.path, 'scripts', 'func_linker_mvp.py')).existsSync(),
        isTrue,
      );
      expect(
        File(p.join(root.path, 'scripts', 'pack_hotfix_zip.py')).existsSync(),
        isTrue,
      );
    });

    test('hotfixZip and baselineDir are under build/ohos/flutterpatch', () {
      final project = Directory.systemTemp.createTempSync('ohos_pipe_proj_');
      addTearDown(() {
        if (project.existsSync()) project.deleteSync(recursive: true);
      });
      final pipe = OhosHotfixPipeline(
        projectRoot: project,
        flutterRoot: Directory('/tmp/fake-flutter'),
      );
      expect(
        pipe.hotfixZip.path,
        equals(
          p.join(project.path, 'build', 'ohos', 'flutterpatch', 'hotfix.zip'),
        ),
      );
      expect(
        pipe.baselineDir.path,
        equals(
          p.join(project.path, 'build', 'ohos', 'flutterpatch', 'baseline'),
        ),
      );
    });
  });
}
