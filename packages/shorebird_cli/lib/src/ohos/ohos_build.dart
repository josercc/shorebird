import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/config/config.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/ohos/ohos_flutter.dart';
import 'package:shorebird_cli/src/ohos/ohos_hotfix_pipeline.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/toolchain/flutterpatch_rc.dart';
import 'package:yaml/yaml.dart';

/// Resolves HarmonyOS (ohos) build settings for flutterpatch release/patch.
///
/// The Flutter **project root** is the build workspace. HarmonyOS native
/// sources may live beside Flutter via `shorebird.yaml` `ohos:` (same as
/// `android:` / `ios:`). Legacy `ohos.workspace` / `out_app` / `out_zip`
/// are not required.
///
/// Default artifacts (under the Flutter project):
/// - `.app` → `build/ohos/app/*.app` (from `flutter build app`)
/// - baseline → `build/ohos/flutterpatch/baseline/` (dbc/linker input)
/// - `hotfix.zip` → `build/ohos/flutterpatch/hotfix.zip` (dbc+linker pipeline)
class OhosBuildConfig {
  OhosBuildConfig({
    required this.projectRoot,
    required this.ohosProject,
    required this.bundleName,
    required this.flutterBinary,
    this.precheckReportRel,
  });

  /// Flutter project root (`pubspec.yaml`).
  final Directory projectRoot;

  /// HarmonyOS project root (`AppScope` / `entry` / …).
  ///
  /// Defaults to `<flutter>/ohos`, or `shorebird.yaml` `ohos:` when set.
  final Directory ohosProject;

  /// HarmonyOS bundleName (from app.json5 / override).
  final String bundleName;

  /// Absolute path to the OHOS-pinned `flutter` binary.
  final String flutterBinary;

  /// Optional precheck JSON relative to [projectRoot].
  final String? precheckReportRel;

  /// Alias used by engine mirror / callers that previously said "workspace".
  Directory get workspace => projectRoot;

  /// Stable flutterpatch output directory.
  Directory get flutterpatchOutDir => Directory(
        p.join(projectRoot.path, 'build', 'ohos', 'flutterpatch'),
      );

  /// Default hotfix.zip path.
  File get outZip => File(
        p.join(flutterpatchOutDir.path, 'hotfix.zip'),
      );

  /// Relative path string for logs (patcher messages).
  String get outAppRel => 'build/ohos/app/*.app';

  /// Relative path string for logs.
  String get outZipRel => 'build/ohos/flutterpatch/hotfix.zip';

  /// Best-effort signed `.app` from the last `flutter build app`.
  File? get outApp {
    return findBuiltApp(projectRoot, ohosProject: ohosProject);
  }

  /// Patch-time surface precheck JSON, if configured or present at default.
  File? get precheckReport {
    final rel = precheckReportRel?.trim();
    if (rel != null && rel.isNotEmpty) {
      return File(
        p.isAbsolute(rel) ? rel : p.join(projectRoot.path, rel),
      );
    }
    final fallback = File(
      p.join(flutterpatchOutDir.path, 'precheck_patch_surface.json'),
    );
    return fallback.existsSync() ? fallback : null;
  }

  /// Resolve HarmonyOS `bundleName` for init / upload binding.
  ///
  /// Order: [explicit] → `FLUTTERPATCH_OHOS_BUNDLE` →
  /// `[ohosProject]/**/app.json5` (`bundleName`). Not read from
  /// `shorebird.yaml`.
  static String? resolveBundleName({
    required Directory projectRoot,
    Directory? ohosProject,
    String? explicit,
  }) {
    final fromExplicit = explicit?.trim();
    if (fromExplicit != null && fromExplicit.isNotEmpty) {
      return fromExplicit;
    }

    final env = Platform.environment['FLUTTERPATCH_OHOS_BUNDLE']?.trim();
    if (env != null && env.isNotEmpty) return env;

    final ohosDir = ohosProject ?? _resolveOhosDir(projectRoot);
    final inferred = _inferBundleNameFromOhosDir(ohosDir);
    if (inferred != null && inferred.isNotEmpty) return inferred;

    return null;
  }

  /// Newest `*.app` from Flutter-OH / flutterpatch staging dirs.
  ///
  /// Searches (in order of preference after mtime):
  /// - `<flutter>/build/ohos/app/*.app` (flutterpatch staging)
  /// - `<flutter>/.ohos/build/outputs/**/*.app` (Flutter module ephemeral host)
  /// - `<ohos>/build/outputs/**/*.app` (configured host / hvigor default)
  ///
  /// Newer Hvigor builds may emit a leading-dot name
  /// (`.ohos-default-signed.app`) while Flutter-OH expects
  /// `ohos-default-signed.app`. Callers should run
  /// [normalizeDottedAppArtifacts] first when recovering from a failed
  /// `flutter build app`.
  static File? findBuiltApp(
    Directory projectRoot, {
    Directory? ohosProject,
  }) {
    final apps = <File>[];
    void collect(Directory dir, {required bool recursive}) {
      if (!dir.existsSync()) return;
      final entities = recursive
          ? dir.listSync(recursive: true, followLinks: false)
          : dir.listSync(followLinks: false);
      for (final entity in entities) {
        if (entity is! File) continue;
        if (!entity.path.toLowerCase().endsWith('.app')) continue;
        apps.add(entity);
      }
    }

    collect(
      Directory(p.join(projectRoot.path, 'build', 'ohos', 'app')),
      recursive: false,
    );
    for (final ohosDir in _candidateOhosBuildRoots(
      projectRoot,
      ohosProject: ohosProject,
    )) {
      collect(
        Directory(p.join(ohosDir.path, 'build', 'outputs')),
        recursive: true,
      );
    }
    if (apps.isEmpty) return null;

    int score(File f) {
      final name = p.basename(f.path).toLowerCase();
      // Prefer device/profile-signed packages when several exist.
      if (name.contains('signed') && !name.contains('unsigned')) return 2;
      if (name.contains('unsigned')) return 0;
      return 1;
    }

    apps.sort((a, b) {
      final byScore = score(b).compareTo(score(a));
      if (byScore != 0) return byScore;
      return b.statSync().modified.compareTo(a.statSync().modified);
    });
    return apps.first;
  }

  /// OHOS dirs that may contain Hvigor `.app` outputs for this Flutter project.
  ///
  /// Includes the configured host (`shorebird.yaml` `ohos:`) **and** the
  /// Flutter-OH module ephemeral host (`<flutter>/.ohos`), which is where
  /// `flutter build app` often writes when the Flutter project is a module.
  static List<Directory> _candidateOhosBuildRoots(
    Directory projectRoot, {
    Directory? ohosProject,
  }) {
    final seen = <String>{};
    final out = <Directory>[];
    void add(Directory dir) {
      final key = p.normalize(dir.path);
      if (!seen.add(key)) return;
      out.add(Directory(key));
    }

    add(ohosProject ?? _resolveOhosDir(projectRoot));
    add(Directory(p.join(projectRoot.path, '.ohos')));
    add(Directory(p.join(projectRoot.path, 'ohos')));
    return out;
  }

  /// Rename Hvigor leading-dot `.app` packages to the names Flutter-OH
  /// expects (`ohos-default-signed.app`, …).
  ///
  /// When [projectRoot] is set, also scans Flutter module `.ohos` / `ohos`
  /// output dirs (not only [ohosProject]).
  ///
  /// Returns the files that were renamed. No-op when the non-dotted path
  /// already exists.
  static List<File> normalizeDottedAppArtifacts(
    Directory ohosProject, {
    Directory? projectRoot,
  }) {
    final roots = projectRoot == null
        ? <Directory>[ohosProject]
        : _candidateOhosBuildRoots(projectRoot, ohosProject: ohosProject);

    final renamed = <File>[];
    for (final root in roots) {
      final out = Directory(p.join(root.path, 'build', 'outputs'));
      if (!out.existsSync()) continue;

      for (final entity in out.listSync(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        final base = p.basename(entity.path);
        if (!base.startsWith('.') || !base.toLowerCase().endsWith('.app')) {
          continue;
        }
        final targetName = base.substring(1);
        if (targetName.isEmpty || targetName.startsWith('.')) continue;

        final target = File(p.join(p.dirname(entity.path), targetName));
        if (target.existsSync()) continue;

        entity.renameSync(target.path);
        renamed.add(target);
      }
    }
    return renamed;
  }

  /// Staging / upload basename without a leading dot.
  static String appArtifactBasename(File app) {
    var name = p.basename(app.path);
    while (name.startsWith('.')) {
      name = name.substring(1);
    }
    return name.isEmpty ? p.basename(app.path) : name;
  }

  /// Ensures `<flutter>/ohos` points at the configured HarmonyOS host.
  ///
  /// Flutter Module builds only treat a sibling `ohos/` directory as the
  /// editable host (otherwise they use ephemeral `.ohos`). When
  /// `shorebird.yaml` sets `ohos: ../ohos` (or an absolute path), create or
  /// refresh a symlink so `flutter build app` uses that host — no manual
  /// `ln -sfn` required.
  ///
  /// - Missing `ohos/` → create symlink to [ohosProject]
  /// - Correct symlink → no-op
  /// - Wrong symlink → replace
  /// - Real directory that is not [ohosProject] → [StateError]
  static void ensureEditableOhosLink({
    required Directory projectRoot,
    required Directory ohosProject,
  }) {
    final editablePath = p.normalize(
      Directory(p.join(projectRoot.path, 'ohos')).absolute.path,
    );
    final targetPath = _canonicalPath(ohosProject.path);

    if (_canonicalPath(editablePath) == targetPath) {
      return;
    }

    if (!Directory(targetPath).existsSync()) {
      throw StateError(
        'Configured HarmonyOS host missing: $targetPath\n'
        'Set shorebird.yaml `ohos:` to an existing host project '
        '(e.g. `ohos: ../ohos`).',
      );
    }

    final link = Link(editablePath);
    final type = FileSystemEntity.typeSync(
      editablePath,
      followLinks: false,
    );
    final projectAbs = _canonicalPath(projectRoot.path);

    if (type == FileSystemEntityType.notFound) {
      final relative = p.relative(targetPath, from: projectAbs);
      link.createSync(relative);
      logger.info(
        'Linked $editablePath → $relative (shorebird.yaml ohos:)',
      );
      return;
    }

    if (type == FileSystemEntityType.link) {
      final resolved = _canonicalPath(link.resolveSymbolicLinksSync());
      if (resolved == targetPath) {
        return;
      }
      link.deleteSync();
      final relative = p.relative(targetPath, from: projectAbs);
      link.createSync(relative);
      logger.info(
        'Updated ohos link → $relative (shorebird.yaml ohos:)',
      );
      return;
    }

    throw StateError(
      'Flutter project has a real `ohos/` at $editablePath that is not the '
      'configured HarmonyOS host ($targetPath).\n'
      'Remove or rename it, or set shorebird.yaml `ohos:` to that directory. '
      'Do not manually maintain a second host tree beside the Flutter module.',
    );
  }

  /// Absolute path with symlinks resolved (macOS `/var` → `/private/var`).
  static String _canonicalPath(String path) {
    final absolute = p.normalize(p.isAbsolute(path) ? path : p.absolute(path));
    try {
      return p.normalize(File(absolute).resolveSymbolicLinksSync());
    } on FileSystemException {
      // Path may not exist yet (e.g. editable ohos/ before linking).
      final parent = p.dirname(absolute);
      try {
        final parentCanon = p.normalize(
          Directory(parent).resolveSymbolicLinksSync(),
        );
        return p.normalize(p.join(parentCanon, p.basename(absolute)));
      } on FileSystemException {
        return absolute;
      }
    }
  }

  /// Resolves the HarmonyOS project directory.
  ///
  /// Order: [ohosProject] → `shorebird.yaml` `ohos:` → `<flutter>/ohos`.
  static Directory _resolveOhosDir(Directory projectRoot) {
    try {
      final yaml = shorebirdEnv.getShorebirdYaml();
      final yamlRoot =
          shorebirdEnv.getShorebirdProjectRoot() ?? projectRoot;
      final dirs = resolveProjectDirs(
        yaml: yaml,
        yamlRoot: yamlRoot,
        cwd: projectRoot,
      );
      if (dirs.ohos != null && dirs.ohos!.isNotEmpty) {
        return Directory(dirs.ohos!);
      }
      return Directory(p.join(dirs.flutter, 'ohos'));
    } on Object {
      return Directory(p.join(projectRoot.path, 'ohos'));
    }
  }

  static OhosBuildConfig resolve({
    required Directory projectRoot,
    Directory? ohosProject,
  }) {
    if (!projectRoot.existsSync()) {
      throw StateError('Flutter project root missing: ${projectRoot.path}');
    }
    if (!File(p.join(projectRoot.path, 'pubspec.yaml')).existsSync()) {
      throw StateError(
        'Not a Flutter project (missing pubspec.yaml): ${projectRoot.path}',
      );
    }
    final ohosDir = ohosProject ?? _resolveOhosDir(projectRoot);
    if (!ohosDir.existsSync()) {
      throw StateError(
        'Missing HarmonyOS project at ${ohosDir.path}.\n'
        'Set shorebird.yaml `ohos:` (like android/ios), e.g. `ohos: ../ohos`, '
        'or place an `ohos/` directory under the Flutter project.',
      );
    }

    final bundleName = resolveBundleName(
      projectRoot: projectRoot,
      ohosProject: ohosDir,
    );
    if (bundleName == null || bundleName.isEmpty) {
      throw StateError(
        'HarmonyOS bundleName not found.\n'
        'Set bundleName in ${ohosDir.path}/**/app.json5, or pass '
        '--bundle-name / FLUTTERPATCH_OHOS_BUNDLE.',
      );
    }

    final flutterBin = _resolveFlutterBinary(projectRoot: projectRoot);
    final rawOhos = _readOhosMap(projectRoot);
    final precheck = rawOhos['precheck_report']?.toString().trim();

    // Soft-deprecate leftover yaml keys that used to be required.
    for (final key in ['workspace', 'build_script', 'out_app', 'out_zip']) {
      final value = rawOhos[key]?.toString().trim();
      if (value != null && value.isNotEmpty) {
        logger.warn(
          'shorebird.yaml ohos.$key is ignored. '
          'Use top-level `ohos:` for the HarmonyOS project path (like '
          'android/ios). Builds use the Flutter project root, '
          '`flutter build app`, and tool/ohos_hotfix.',
        );
        break;
      }
    }

    return OhosBuildConfig(
      projectRoot: projectRoot,
      ohosProject: ohosDir,
      bundleName: bundleName,
      flutterBinary: flutterBin,
      precheckReportRel:
          (precheck != null && precheck.isNotEmpty) ? precheck : null,
    );
  }

  /// OHOS Flutter SDK root derived from [flutterBinary].
  Directory get flutterSdkRoot =>
      Directory(p.dirname(p.dirname(flutterBinary)));

  /// User-facing OHOS Flutter version for build logs (not Shorebird pin).
  ///
  /// Prefer the `flutter_ohos/<tag>` cache directory name (e.g.
  /// `3.41.9+ohos-1.0.4`), then fall back to the active OHOS selection.
  String get flutterVersionLabel {
    final rootName = p.basename(flutterSdkRoot.path).trim();
    if (rootName.isNotEmpty && rootName != 'flutter_ohos') {
      return rootName;
    }
    final current = ohosFlutter.currentVersion?.trim();
    if (current != null && current.isNotEmpty) return current;
    return rootName.isEmpty ? 'unknown' : rootName;
  }

  /// Runs `flutter build app --release` and captures dbc/linker baseline.
  Future<File> buildReleaseApp({
    String? versionName,
    String? versionCode,
  }) async {
    flutterpatchOutDir.createSync(recursive: true);
    final explicitVersion = _hasExplicitVersion(
      versionName: versionName,
      versionCode: versionCode,
    );
    if (explicitVersion) {
      // Avoid "flutter build failed but found stale .app" recovering a
      // previous package whose version does not match this CLI invocation.
      clearStaleAppArtifacts(projectRoot, ohosProject: ohosProject);
    }
    await _runFlutterBuildApp(
      versionName: versionName,
      versionCode: versionCode,
    );
    final app = findBuiltApp(projectRoot, ohosProject: ohosProject);
    if (app == null || !app.existsSync()) {
      throw StateError(
        'flutter build app finished but no .app under '
        '${p.join(projectRoot.path, 'build', 'ohos', 'app')} or '
        '${p.join(ohosProject.path, 'build', 'outputs')}',
      );
    }
    _stageBuiltApp(projectRoot, app);
    assertAppContainsHotfixEngine(app);
    assertPackagedVersionMatches(
      app,
      versionName: versionName,
      versionCode: versionCode,
    );

    // Baseline AOT for later `flutterpatch patch` (dbc/linker).
    try {
      await OhosHotfixPipeline(
        projectRoot: projectRoot,
        flutterRoot: flutterSdkRoot,
      ).captureBaseline();
    } on Object catch (error) {
      logger.warn(
        'OHOS hotfix baseline capture failed (patch will need a re-release): '
        '$error',
      );
    }
    return app;
  }

  /// Copy Flutter-OH output into `build/ohos/app/` when that staging dir
  /// does not already contain the file (keeps releaser paths stable).
  static void _stageBuiltApp(Directory projectRoot, File app) {
    final stagedDir = Directory(p.join(projectRoot.path, 'build', 'ohos', 'app'))
      ..createSync(recursive: true);
    final staged = File(
      p.join(stagedDir.path, appArtifactBasename(app)),
    );
    if (p.equals(app.path, staged.path)) return;
    app.copySync(staged.path);
    logger.info('Staged ${appArtifactBasename(app)} → ${staged.path}');
  }

  /// Fail release early if the packaged `.app` still has a community engine.
  static void assertAppContainsHotfixEngine(File app) {
    final r = Process.runSync('python3', [
      '-c',
      r'''
import sys, zipfile, io
from pathlib import Path
needle = b"DartHotfix_PrepareEx"
app = Path(sys.argv[1])
with zipfile.ZipFile(app) as z:
    haps = [n for n in z.namelist() if n.endswith(".hap")]
    if not haps:
        print("no_hap")
        sys.exit(2)
    found_so = False
    for hap in haps:
        with zipfile.ZipFile(io.BytesIO(z.read(hap))) as hz:
            for n in hz.namelist():
                if not n.endswith("libflutter.so"):
                    continue
                found_so = True
                data = hz.read(n)
                if needle in data:
                    print("ok")
                    sys.exit(0)
    print("missing_probe" if found_so else "no_libflutter")
    sys.exit(1)
''',
      app.path,
    ]);
    final status = (r.stdout as String).trim();
    if (r.exitCode == 0 && status == 'ok') {
      logger.info(
        'Verified DartHotfix_PrepareEx in ${p.basename(app.path)}',
      );
      return;
    }
    stderr.write(r.stderr);
    throw StateError(
      'Built ${app.path} is missing hotfix engine marker '
      'DartHotfix_PrepareEx (probe=$status).\n'
      'flutterpatch should wire libflutter.so into arm64_v8a_release.har '
      'before `flutter build app`. Re-run after '
      '`flutterpatch flutter use <version> --ohos` (or release again).',
    );
  }

  /// Builds patch `.app` + slim `hotfix.zip` via the built-in dbc/linker
  /// pipeline (`tool/ohos_hotfix/run_pipeline.py`).
  Future<File> buildPatchZip({bool full = true}) async {
    flutterpatchOutDir.createSync(recursive: true);
    // Keep a fresh host .app for archive diffs.
    await _runFlutterBuildApp();

    final zip = await OhosHotfixPipeline(
      projectRoot: projectRoot,
      flutterRoot: flutterSdkRoot,
    ).buildHotfixZip();
    return zip;
  }

  Future<void> _runFlutterBuildApp({
    String? versionName,
    String? versionCode,
  }) async {
    if (!File(flutterBinary).existsSync()) {
      throw StateError(
        'OHOS Flutter binary missing: $flutterBinary\n'
        'Run: flutterpatch flutter use <version> --ohos',
      );
    }
    final args = <String>['build', 'app', '--release'];
    final name = versionName?.trim();
    final code = versionCode?.trim();
    if (name != null && name.isNotEmpty) {
      args.addAll(['--build-name', name]);
    }
    if (code != null && code.isNotEmpty) {
      args.addAll(['--build-number', code]);
    }

    // Flutter Module `flutter build app` only sees `<flutter>/ohos` (or
    // falls back to ephemeral `.ohos`). Wire shorebird.yaml `ohos:` there.
    ensureEditableOhosLink(
      projectRoot: projectRoot,
      ohosProject: ohosProject,
    );

    // Host SDK ≤API24 lacks AutoFill(API26) types used by Flutter-OH embedding.
    ohosFlutter.patchAutofillForHostSdk(
      flutterRoot: flutterSdkRoot,
      projectOhosDir: ohosProject,
    );
    // Flutter Module `.ohos` otherwise ignores local.properties version.
    ohosFlutter.patchModuleVersionInject(
      flutterRoot: flutterSdkRoot,
      projectRoot: projectRoot,
    );

    logger.info('Running: $flutterBinary ${args.join(' ')}');
    final r = await Process.run(
      flutterBinary,
      args,
      workingDirectory: projectRoot.path,
      environment: {
        ...Platform.environment,
        'FLUTTER_ROOT': p.dirname(p.dirname(flutterBinary)),
      },
    );
    stdout.write(r.stdout);
    stderr.write(r.stderr);

    // Hvigor may succeed while Flutter-OH fails looking for
    // `ohos-default-signed.app` because the file was written as
    // `.ohos-default-signed.app` under the module ephemeral `.ohos/`
    // host (which can differ from shorebird.yaml `ohos:`).
    final normalized = normalizeDottedAppArtifacts(
      ohosProject,
      projectRoot: projectRoot,
    );
    if (normalized.isNotEmpty) {
      logger.info(
        'Normalized ${normalized.length} leading-dot Hvigor .app '
        'artifact(s) for Flutter-OH.',
      );
    }

    if (r.exitCode != 0) {
      final recovered = findBuiltApp(
        projectRoot,
        ohosProject: ohosProject,
      );
      if (recovered != null && recovered.existsSync()) {
        logger.warn(
          'flutter build app exited ${r.exitCode}, but found '
          '${p.basename(recovered.path)} after normalizing leading-dot '
          'Hvigor output. Continuing.',
        );
        return;
      }
      throw StateError('flutter build app failed rc=${r.exitCode}');
    }
  }

  static bool _hasExplicitVersion({
    String? versionName,
    String? versionCode,
  }) {
    final name = versionName?.trim();
    final code = versionCode?.trim();
    return (name != null && name.isNotEmpty) ||
        (code != null && code.isNotEmpty);
  }

  /// Delete previously staged / Hvigor `.app` outputs so a failed build
  /// cannot silently reuse an older package.
  static void clearStaleAppArtifacts(
    Directory projectRoot, {
    Directory? ohosProject,
  }) {
    final removed = <String>[];
    void tryDelete(File file) {
      if (!file.existsSync()) return;
      file.deleteSync();
      removed.add(file.path);
    }

    final staged = Directory(p.join(projectRoot.path, 'build', 'ohos', 'app'));
    if (staged.existsSync()) {
      for (final entity in staged.listSync(followLinks: false)) {
        if (entity is File && entity.path.toLowerCase().endsWith('.app')) {
          tryDelete(entity);
        }
      }
    }
    for (final ohosDir in _candidateOhosBuildRoots(
      projectRoot,
      ohosProject: ohosProject,
    )) {
      final out = Directory(p.join(ohosDir.path, 'build', 'outputs'));
      if (!out.existsSync()) continue;
      for (final entity in out.listSync(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        if (!entity.path.toLowerCase().endsWith('.app')) continue;
        tryDelete(entity);
      }
    }
    if (removed.isNotEmpty) {
      logger.info(
        'Cleared ${removed.length} stale OHOS .app artifact(s) before rebuild',
      );
    }
  }

  /// Fail when the packaged `.app` version differs from CLI build args.
  ///
  /// No-op when neither [versionName] nor [versionCode] was requested.
  static void assertPackagedVersionMatches(
    File app, {
    String? versionName,
    String? versionCode,
  }) {
    final expectedName = versionName?.trim();
    final expectedCode = versionCode?.trim();
    if ((expectedName == null || expectedName.isEmpty) &&
        (expectedCode == null || expectedCode.isEmpty)) {
      return;
    }

    final packaged = readVersionFromApp(app);
    final plus = packaged.indexOf('+');
    final packagedName = plus >= 0 ? packaged.substring(0, plus) : packaged;
    final packagedCode = plus >= 0 ? packaged.substring(plus + 1) : '';

    final mismatches = <String>[];
    if (expectedName != null &&
        expectedName.isNotEmpty &&
        packagedName != expectedName) {
      mismatches.add(
        'versionName: expected "$expectedName", packaged "$packagedName"',
      );
    }
    if (expectedCode != null &&
        expectedCode.isNotEmpty &&
        packagedCode != expectedCode) {
      mismatches.add(
        'versionCode: expected "$expectedCode", packaged "$packagedCode"',
      );
    }
    if (mismatches.isEmpty) {
      logger.info(
        'Verified packaged version $packaged matches '
        '--build-name/--build-number',
      );
      return;
    }

    final expected = [
      if (expectedName != null && expectedName.isNotEmpty) expectedName,
      if (expectedCode != null && expectedCode.isNotEmpty) expectedCode,
    ].join('+');
    throw StateError(
      'OHOS packaged version does not match CLI build args.\n'
      '  expected: $expected\n'
      '  packaged: $packaged (${app.path})\n'
      '  ${mismatches.join('\n  ')}\n'
      'Refusing to publish a mismatched release. Common causes:\n'
      '  - Flutter Module `.ohos` ignored build-name/number '
      '(flutter-hvigor-plugin type=1)\n'
      '  - Stale ohos-default-signed.app reused after a failed Hvigor build\n'
      'Fix: ensure Module version inject patch applied, wipe stale .app, '
      'rebuild.',
    );
  }

  static String readVersionFromApp(File app) {
    // Prefer pack.info on the .app; fall back to entry HAP module.json.
    final r = Process.runSync('python3', [
      '-c',
      r'''
import json, zipfile, sys, io
from pathlib import Path
app = Path(sys.argv[1])
with zipfile.ZipFile(app) as z:
    if "pack.info" in z.namelist():
        pack = json.loads(z.read("pack.info"))
        ver = ((pack.get("summary") or {}).get("app") or {}).get("version") or {}
        name = ver.get("name")
        code = ver.get("code")
        if name is not None and code is not None:
            print(f"{name}+{code}")
            sys.exit(0)
    hap = next((n for n in z.namelist() if n.endswith(".hap")), None)
    if hap is None:
        print("no_hap", file=sys.stderr)
        sys.exit(1)
    with zipfile.ZipFile(io.BytesIO(z.read(hap))) as hz:
        mod = json.loads(hz.read("module.json"))
app_sec = mod.get("app") or {}
vn = app_sec.get("versionName", "0.0.0")
vc = app_sec.get("versionCode", 0)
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

  static String _resolveFlutterBinary({required Directory projectRoot}) {
    final fromEnv = Platform.environment['FLUTTER_ROOT']?.trim();
    if (fromEnv != null && fromEnv.isNotEmpty) {
      final bin = ohosFlutter.flutterBinaryFor(Directory(fromEnv));
      if (bin.existsSync()) return bin.path;
    }

    final current = ohosFlutter.currentFlutterRoot;
    if (current != null) {
      final bin = ohosFlutter.flutterBinaryFor(current);
      if (bin.existsSync()) return bin.path;
    }

    final rc = FlutterpatchRcStore().load(cwd: projectRoot);
    final pin = rc.ohos?.flutter ?? ohosFlutter.currentVersion;
    if (pin != null && pin.isNotEmpty) {
      String installRoot;
      try {
        installRoot = shorebirdEnv.shorebirdRoot.path;
      } on Object {
        installRoot = p.join(
          Platform.environment['HOME'] ??
              Platform.environment['USERPROFILE'] ??
              '',
          '.flutterpatch',
        );
      }
      for (final tag in _candidateCacheTags(pin)) {
        final dir = Directory(
          p.join(installRoot, 'bin', 'cache', 'flutter_ohos', tag),
        );
        final bin = ohosFlutter.flutterBinaryFor(dir);
        if (bin.existsSync()) return bin.path;
      }
    }

    throw StateError(
      'No OHOS Flutter SDK found.\n'
      'Run: flutterpatch flutter use <version> --ohos\n'
      'or set FLUTTER_ROOT to a CPF Flutter-OH SDK with hotfix engine.',
    );
  }

  static List<String> _candidateCacheTags(String pin) {
    final trimmed = pin.trim();
    final tags = <String>{trimmed};
    // pin id 3.41.9 → community tag often 3.41.9+ohos-1.0.4
    if (RegExp(r'^\d+\.\d+\.\d+$').hasMatch(trimmed)) {
      tags.add('$trimmed+ohos-1.0.4');
    }
    // displayVersion may already be communityTag or flutterVersion
    if (trimmed.contains('+ohos') && trimmed.endsWith('-hotfix')) {
      tags.add(trimmed.replaceFirst(RegExp(r'-hotfix$'), ''));
    }
    return tags.toList();
  }

  static Map<dynamic, dynamic> _readOhosMap(Directory projectRoot) {
    final yamlFile = File(p.join(projectRoot.path, 'shorebird.yaml'));
    if (!yamlFile.existsSync()) return const {};
    try {
      final doc = loadYaml(yamlFile.readAsStringSync());
      if (doc is! YamlMap) return const {};
      final ohos = doc['ohos'];
      // Preferred form is a path string (`ohos: ../ohos`); legacy map still
      // carries optional keys like `precheck_report`.
      if (ohos is YamlMap) {
        return Map<dynamic, dynamic>.from(ohos);
      }
    } on Object {
      // ignore malformed
    }
    return const {};
  }

  /// Best-effort read of `bundleName` from HarmonyOS `app.json5` files.
  static String? _inferBundleNameFromOhosDir(Directory ohosRoot) {
    if (!ohosRoot.existsSync()) return null;

    final bundleNamePattern = RegExp(
      r'''["']?bundleName["']?\s*:\s*["']([^"']+)["']''',
    );
    try {
      for (final entity in ohosRoot.listSync(recursive: true)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (name != 'app.json5' && name != 'app.json') continue;
        final match = bundleNamePattern.firstMatch(entity.readAsStringSync());
        final value = match?.group(1)?.trim();
        if (value != null && value.isNotEmpty) return value;
      }
    } on Object {
      // ignore IO / permission errors during inference
    }
    return null;
  }
}
