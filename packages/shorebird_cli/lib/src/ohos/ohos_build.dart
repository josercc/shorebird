import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

/// Resolves HarmonyOS (ohos) build settings for flutterpatch release/patch.
///
/// Config sources (later overrides earlier):
/// 1. Env `FLUTTERPATCH_OHOS_WORKSPACE`
/// 2. Optional `ohos:` map in shorebird.yaml
/// 3. The Flutter project root when it already contains the build script
///
/// There is **no** machine-specific default path. Outsiders must set workspace
/// explicitly or keep the ohos toolchain scripts inside the Flutter project.
class OhosBuildConfig {
  OhosBuildConfig({
    required this.workspace,
    required this.bundleName,
    required this.releaseScript,
    required this.outAppRel,
    required this.outZipRel,
  });

  /// Hotfix packaging workspace (scripts + output/).
  final Directory workspace;

  /// HarmonyOS bundleName (AGC / bm dump).
  final String bundleName;

  /// Absolute path to release build script (bash).
  final String releaseScript;

  /// .app path relative to [workspace].
  final String outAppRel;

  /// hotfix.zip path relative to [workspace].
  final String outZipRel;

  File get outApp => File(p.join(workspace.path, outAppRel));
  File get outZip => File(p.join(workspace.path, outZipRel));

  /// Patch-time surface precheck JSON written by `scripts/precheck_patch_surface.py`.
  File get precheckReport =>
      File(p.join(workspace.path, 'temp/demo_user/out/precheck_patch_surface.json'));

  static OhosBuildConfig resolve({required Directory projectRoot}) {
    final rawOhos = _readOhosMap(projectRoot);
    final envWs = Platform.environment['FLUTTERPATCH_OHOS_WORKSPACE'];
    final wsPath = (envWs != null && envWs.trim().isNotEmpty)
        ? envWs.trim()
        : (rawOhos['workspace']?.toString() ??
            _workspaceFromProject(projectRoot, rawOhos));
    final workspace = Directory(p.normalize(wsPath));
    if (!workspace.existsSync()) {
      throw StateError(
        'ohos workspace missing: ${workspace.path}\n'
        'Set FLUTTERPATCH_OHOS_WORKSPACE or shorebird.yaml:\n'
        '  ohos:\n'
        '    workspace: /path/to/hotfix_workspace\n'
        'Or place scripts/demo_user_build.sh inside the Flutter project root.',
      );
    }

    final scriptRel = Platform.environment['FLUTTERPATCH_OHOS_BUILD_SCRIPT'] ??
        rawOhos['build_script']?.toString() ??
        'scripts/demo_user_build.sh';
    final script = p.isAbsolute(scriptRel)
        ? scriptRel
        : p.join(workspace.path, scriptRel);
    if (!File(script).existsSync()) {
      throw StateError('ohos build script missing: $script');
    }

    return OhosBuildConfig(
      workspace: workspace,
      bundleName: Platform.environment['FLUTTERPATCH_OHOS_BUNDLE'] ??
          rawOhos['bundle_name']?.toString() ??
          'com.winner.metapp.hm',
      releaseScript: script,
      outAppRel: rawOhos['out_app']?.toString() ??
          'output/demo_user/metapp_hm_hotfix_demo-release-signed.app',
      outZipRel:
          rawOhos['out_zip']?.toString() ?? 'output/demo_user/hotfix.zip',
    );
  }

  /// Runs gallery release build → signed `.app` (+ baseline `hotfix.zip`).
  Future<File> buildReleaseApp({
    String? versionName,
    String? versionCode,
  }) async {
    final env = Map<String, String>.from(Platform.environment);
    if (versionName != null && versionName.isNotEmpty) {
      env['DEMO_VERSION_NAME'] = versionName;
    }
    if (versionCode != null && versionCode.isNotEmpty) {
      env['DEMO_VERSION_CODE'] = versionCode;
    }
    final r = await Process.run(
      'bash',
      [releaseScript, '--mode', 'gallery'],
      workingDirectory: workspace.path,
      environment: env,
    );
    stdout.write(r.stdout);
    stderr.write(r.stderr);
    if (r.exitCode != 0) {
      throw StateError('ohos release build failed rc=${r.exitCode}');
    }
    if (!outApp.existsSync()) {
      throw StateError('expected .app missing: ${outApp.path}');
    }
    return outApp;
  }

  /// Rebuilds slim `hotfix.zip` (and signed `.app`) for the patch path.
  Future<File> buildPatchZip({bool full = true}) async {
    final env = Map<String, String>.from(Platform.environment);
    final args = <String>['--mode', 'gallery'];
    if (!full) args.add('--skip-compile');
    final r = await Process.run(
      'bash',
      [releaseScript, ...args],
      workingDirectory: workspace.path,
      environment: env,
    );
    stdout.write(r.stdout);
    stderr.write(r.stderr);
    if (r.exitCode != 0) {
      throw StateError('ohos patch build failed rc=${r.exitCode}');
    }
    if (!outZip.existsSync()) {
      throw StateError('expected hotfix.zip missing: ${outZip.path}');
    }
    return outZip;
  }

  static String readVersionFromApp(File app) {
    // .app is a zip; module.json inside entry hap has versionName+versionCode.
    final r = Process.runSync('python3', [
      '-c',
      '''
import json, zipfile, sys
from pathlib import Path
app = Path(sys.argv[1])
with zipfile.ZipFile(app) as z:
    hap = next(n for n in z.namelist() if n.endswith(".hap"))
    data = z.read(hap)
tmp = Path("/tmp/_ohos_entry.hap")
tmp.write_bytes(data)
with zipfile.ZipFile(tmp) as z:
    mod = json.loads(z.read("module.json"))
vn = mod.get("app", {}).get("versionName", "0.0.0")
vc = mod.get("app", {}).get("versionCode", 0)
print(f"{vn}+{vc}")
''',
      app.path,
    ]);
    if (r.exitCode != 0) {
      stderr.write(r.stderr);
      throw StateError('failed to read version from ${app.path}');
    }
    return (r.stdout as String).trim();
  }

  /// Prefer project root when it already vendors the ohos build script.
  static String _workspaceFromProject(
    Directory projectRoot,
    Map<dynamic, dynamic> rawOhos,
  ) {
    final scriptRel = rawOhos['build_script']?.toString() ??
        'scripts/demo_user_build.sh';
    final candidate = p.isAbsolute(scriptRel)
        ? scriptRel
        : p.join(projectRoot.path, scriptRel);
    if (File(candidate).existsSync()) {
      return projectRoot.path;
    }
    throw StateError(
      'ohos workspace not configured.\n'
      'Set FLUTTERPATCH_OHOS_WORKSPACE, or add to shorebird.yaml:\n'
      '  ohos:\n'
      '    workspace: /path/to/hotfix_workspace\n'
      'Or copy scripts/demo_user_build.sh into this project and re-run.\n'
      'Checked project root: ${projectRoot.path}',
    );
  }

  static Map<dynamic, dynamic> _readOhosMap(Directory projectRoot) {
    final yamlFile = File(p.join(projectRoot.path, 'shorebird.yaml'));
    if (!yamlFile.existsSync()) return const {};
    try {
      final doc = loadYaml(yamlFile.readAsStringSync());
      if (doc is YamlMap && doc['ohos'] is YamlMap) {
        return Map<dynamic, dynamic>.from(doc['ohos'] as YamlMap);
      }
    } on Object {
      // ignore malformed
    }
    return const {};
  }
}
