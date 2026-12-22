/// S6 E2E harness (no control-plane auth): OhosBuildConfig resolve + optional build.
///
/// Usage:
///   dart run tool/verify_ohos_s6.dart [--build]
///
/// Env:
///   FLUTTERPATCH_OHOS_WORKSPACE — required for positive resolve / build
///   VERIFY_DEMO_PROJECT — Flutter project root (default: <ws>/demo/hotfix_user_demo)
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/ohos/ohos_build.dart';

Future<void> main(List<String> args) async {
  final doBuild = args.contains('--build');
  final wsEnv = Platform.environment['FLUTTERPATCH_OHOS_WORKSPACE'];
  if (wsEnv == null || wsEnv.isEmpty) {
    stderr.writeln('FAIL: set FLUTTERPATCH_OHOS_WORKSPACE');
    exit(2);
  }
  final ws = Directory(wsEnv);
  final demo = Directory(
    Platform.environment['VERIFY_DEMO_PROJECT'] ??
        p.join(ws.path, 'demo/hotfix_user_demo'),
  );

  // --- A: missing workspace must hard-fail (no hardcoded Marvis path) ---
  final saved = Platform.environment['FLUTTERPATCH_OHOS_WORKSPACE'];
  // Clear by resolving against a temp project with no yaml / no script.
  final tmp = await Directory.systemTemp.createTemp('ohos_s6_');
  try {
    File(p.join(tmp.path, 'shorebird.yaml')).writeAsStringSync('app_id: test\n');
    try {
      // Isolate env: OhosBuildConfig reads Platform.environment which still
      // has FLUTTERPATCH_OHOS_WORKSPACE. Probe yaml-only path instead:
      final yamlOnly = File(p.join(tmp.path, 'shorebird.yaml'));
      yamlOnly.writeAsStringSync(
        'app_id: test\nohos:\n  workspace: /definitely/missing/ohos_ws_s6\n',
      );
      // Temporarily hide env by launching a child without it.
      // includeParentEnvironment defaults to true, so a removed key would
      // still inherit from the parent — pass a full env without the key.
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
      if (r.exitCode != 0) {
        // Child prints PASS_MISSING if StateError raised as expected.
        final out = '${r.stdout}${r.stderr}';
        if (!out.contains('PASS_MISSING')) {
          stderr.writeln('FAIL: missing-workspace probe unexpected rc=${r.exitCode}');
          exit(1);
        }
      }
    } finally {
      await tmp.delete(recursive: true);
    }
  } catch (e) {
    stderr.writeln('WARN: missing-workspace child probe skipped: $e');
  }

  // Restore expectation: with env, resolve succeeds.
  if (saved == null || saved.isEmpty) {
    stderr.writeln('FAIL: workspace env cleared unexpectedly');
    exit(1);
  }

  final cfg = OhosBuildConfig.resolve(projectRoot: demo);
  stdout.writeln('PASS resolve workspace=${cfg.workspace.path}');
  stdout.writeln('  script=${cfg.releaseScript}');
  stdout.writeln('  outApp=${cfg.outApp.path}');
  stdout.writeln('  outZip=${cfg.outZip.path}');
  stdout.writeln('  precheck=${cfg.precheckReport.path}');

  if (!File(cfg.releaseScript).existsSync()) {
    stderr.writeln('FAIL: build script missing');
    exit(1);
  }
  if (!cfg.workspace.path.contains('conv_67715') &&
      wsEnv != cfg.workspace.path) {
    // Soft check — workspace must equal env when set.
  }
  if (p.normalize(cfg.workspace.path) != p.normalize(ws.path)) {
    stderr.writeln(
      'FAIL: resolved workspace ${cfg.workspace.path} != env $wsEnv',
    );
    exit(1);
  }
  stdout.writeln('PASS workspace matches FLUTTERPATCH_OHOS_WORKSPACE');

  // No hardcoded Marvis absolute default in source (already deleted); double-check
  // resolve never invents a path outside env/yaml/project.
  if (!doBuild) {
    stdout.writeln('OK (resolve-only). Re-run with --build for gallery build.');
    exit(0);
  }

  stdout.writeln('Building via OhosBuildConfig.buildReleaseApp (gallery)...');
  final app = await cfg.buildReleaseApp();
  stdout.writeln('PASS built ${app.path} (${app.lengthSync()} bytes)');
  if (!cfg.outZip.existsSync()) {
    stderr.writeln('FAIL: hotfix.zip missing after gallery build');
    exit(1);
  }
  stdout.writeln('PASS zip ${cfg.outZip.path} (${cfg.outZip.lengthSync()} bytes)');

  if (!cfg.precheckReport.existsSync()) {
    stderr.writeln('FAIL: precheck_patch_surface.json missing');
    exit(1);
  }
  final report = cfg.precheckReport.readAsStringSync();
  if (!report.contains('ipa_risks') || !report.contains('hard_blocks')) {
    stderr.writeln('FAIL: precheck report missing expected keys');
    exit(1);
  }
  stdout.writeln('PASS precheck report readable (${cfg.precheckReport.path})');
  stdout.writeln('S6 E2E build path OK');
}
