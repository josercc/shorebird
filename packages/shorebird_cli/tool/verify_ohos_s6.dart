/// S6 E2E harness (no control-plane auth): OhosBuildConfig resolve + optional build.
///
/// Usage:
///   dart run tool/verify_ohos_s6.dart [--build]
///
/// Env:
///   VERIFY_DEMO_PROJECT — Flutter-OH project root (required)
///   FLUTTER_ROOT / flutter use --ohos — OHOS Flutter SDK for --build
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/ohos/ohos_build.dart';
import 'package:shorebird_cli/src/ohos/ohos_hotfix_pipeline.dart';

Future<void> main(List<String> args) async {
  final doBuild = args.contains('--build');
  final demoPath = Platform.environment['VERIFY_DEMO_PROJECT']?.trim();
  if (demoPath == null || demoPath.isEmpty) {
    stderr.writeln(
      'FAIL: set VERIFY_DEMO_PROJECT to a Flutter-OH app root '
      '(pubspec.yaml + ohos/).',
    );
    exit(2);
  }
  final demo = Directory(demoPath);

  // --- A: incomplete project must hard-fail ---
  final tmp = await Directory.systemTemp.createTemp('ohos_s6_');
  try {
    File(p.join(tmp.path, 'shorebird.yaml')).writeAsStringSync('app_id: test\n');
    File(p.join(tmp.path, 'pubspec.yaml')).writeAsStringSync('name: x\n');
    // No ohos/ → resolve must fail.
    final childEnv = Map<String, String>.from(Platform.environment)
      ..remove('FLUTTERPATCH_OHOS_WORKSPACE');
    final r = await Process.run(
      Platform.resolvedExecutable,
      [
        'run',
        'tool/verify_ohos_s6_child.dart',
        tmp.path,
      ],
      workingDirectory: p.dirname(p.dirname(Platform.script.toFilePath())),
      environment: childEnv,
      includeParentEnvironment: false,
    );
    stdout.write(r.stdout);
    stderr.write(r.stderr);
    final out = '${r.stdout}${r.stderr}';
    if (!out.contains('PASS_MISSING')) {
      stderr.writeln('FAIL: incomplete-project probe unexpected');
      exit(1);
    }
  } finally {
    await tmp.delete(recursive: true);
  }

  final cfg = OhosBuildConfig.resolve(projectRoot: demo);
  stdout.writeln('PASS resolve project=${cfg.projectRoot.path}');
  stdout.writeln('  flutter=${cfg.flutterBinary}');
  stdout.writeln('  outAppRel=${cfg.outAppRel}');
  stdout.writeln('  outZip=${cfg.outZip.path}');
  stdout.writeln('  precheck=${cfg.precheckReport?.path ?? "(unset)"}');

  final toolRoot = OhosHotfixPipeline.resolveToolRoot();
  if (toolRoot == null) {
    stderr.writeln('FAIL: tool/ohos_hotfix (run_pipeline.py) not found');
    exit(1);
  }
  stdout.writeln('PASS ohos hotfix tool=${toolRoot.path}');

  if (p.normalize(cfg.projectRoot.path) != p.normalize(demo.path)) {
    stderr.writeln('FAIL: project root mismatch');
    exit(1);
  }
  stdout.writeln('PASS project-rooted build (no external workspace)');

  if (!doBuild) {
    stdout.writeln(
      'OK (resolve-only). Re-run with --build for flutter build app + '
      'baseline/patch pipeline.',
    );
    exit(0);
  }

  stdout.writeln('Building via OhosBuildConfig.buildReleaseApp...');
  final app = await cfg.buildReleaseApp();
  stdout.writeln('PASS built ${app.path} (${app.lengthSync()} bytes)');

  final baseline = File(
    p.join(cfg.flutterpatchOutDir.path, 'baseline', 'libapp.so'),
  );
  if (!baseline.existsSync()) {
    stderr.writeln(
      'FAIL: baseline missing after release '
      '(${cfg.flutterpatchOutDir.path}/baseline/libapp.so)',
    );
    exit(1);
  }
  stdout.writeln('PASS baseline ${baseline.path}');

  stdout.writeln('Building patch zip via built-in dbc/linker pipeline...');
  final zip = await cfg.buildPatchZip();
  stdout.writeln('PASS zip ${zip.path} (${zip.lengthSync()} bytes)');

  stdout.writeln('OK');
}
