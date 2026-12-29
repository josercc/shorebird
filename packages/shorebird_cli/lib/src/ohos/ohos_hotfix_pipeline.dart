import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';

/// Owns the OHOS dbc/linker hotfix pipeline (vendored under tool/ohos_hotfix).
///
/// - [captureBaseline] after release `flutter build app`
/// - [buildHotfixZip] for patch → `build/ohos/flutterpatch/hotfix.zip`
class OhosHotfixPipeline {
  /// Creates a pipeline for [projectRoot] using [flutterRoot] (OHOS SDK).
  OhosHotfixPipeline({
    required this.projectRoot,
    required this.flutterRoot,
    this.packageName,
  });

  /// Flutter app root.
  final Directory projectRoot;

  /// OHOS-pinned Flutter SDK root.
  final Directory flutterRoot;

  /// Optional pubspec package name override.
  final String? packageName;

  /// Directory containing `run_pipeline.py` + `scripts/`.
  static Directory? resolveToolRoot() {
    final fromEnv =
        Platform.environment['FLUTTERPATCH_OHOS_HOTFIX_HOME']?.trim();
    if (fromEnv != null && fromEnv.isNotEmpty) {
      final dir = Directory(fromEnv);
      if (_isToolRoot(dir)) return dir;
    }

    final candidates = <String>[];

    try {
      candidates.add(
        p.join(shorebirdEnv.shorebirdRoot.path, 'tool', 'ohos_hotfix'),
      );
    } on Object {
      // Zone / env may be unset in unit tests.
    }

    final home = Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'];
    if (home != null && home.trim().isNotEmpty) {
      candidates.add(
        p.join(home.trim(), '.flutterpatch', 'tool', 'ohos_hotfix'),
      );
    }

    candidates.addAll([
      p.join(Directory.current.path, 'tool', 'ohos_hotfix'),
      p.join(
        Directory.current.path,
        'packages',
        'shorebird_cli',
        'tool',
        'ohos_hotfix',
      ),
    ]);

    // Walk up from the running script / snapshot / AOT binary.
    try {
      var dir = File(Platform.script.toFilePath()).parent;
      for (var i = 0; i < 8; i++) {
        candidates
          ..add(p.join(dir.path, 'tool', 'ohos_hotfix'))
          ..add(
            p.join(
              dir.path,
              'packages',
              'shorebird_cli',
              'tool',
              'ohos_hotfix',
            ),
          );
        final parent = dir.parent;
        if (parent.path == dir.path) break;
        dir = parent;
      }
    } on Object {
      // ignore
    }

    for (final path in candidates) {
      final dir = Directory(path);
      if (_isToolRoot(dir)) return dir;
    }
    return null;
  }

  static bool _isToolRoot(Directory dir) {
    return File(p.join(dir.path, 'run_pipeline.py')).existsSync();
  }

  /// Slim hotfix.zip output path.
  File get hotfixZip => File(
        p.join(
          projectRoot.path,
          'build',
          'ohos',
          'flutterpatch',
          'hotfix.zip',
        ),
      );

  /// Release baseline AOT directory.
  Directory get baselineDir => Directory(
        p.join(
          projectRoot.path,
          'build',
          'ohos',
          'flutterpatch',
          'baseline',
        ),
      );

  /// Capture release baseline AOT artifacts for later patch.
  Future<void> captureBaseline() async {
    await _runMode('baseline');
  }

  /// Build slim `hotfix.zip` against the release baseline.
  Future<File> buildHotfixZip() async {
    await _runMode('patch');
    if (!hotfixZip.existsSync()) {
      throw StateError('hotfix.zip missing after pipeline: ${hotfixZip.path}');
    }
    return hotfixZip;
  }

  Future<void> _runMode(String mode) async {
    final toolRoot = resolveToolRoot();
    if (toolRoot == null) {
      throw StateError(
        'OHOS hotfix tool root not found (run_pipeline.py).\n'
        'Expected tool/ohos_hotfix next to the CLI install '
        '(~/.flutterpatch/tool/ohos_hotfix), or set '
        'FLUTTERPATCH_OHOS_HOTFIX_HOME.',
      );
    }

    final python = _python3();
    final args = <String>[
      p.join(toolRoot.path, 'run_pipeline.py'),
      '--flutter-root',
      flutterRoot.path,
      '--project-root',
      projectRoot.path,
      if (packageName != null && packageName!.trim().isNotEmpty)
        ...['--package-name', packageName!.trim()],
      mode,
    ];

    logger.info('OHOS hotfix pipeline: $mode');
    final result = await Process.run(
      python,
      args,
      workingDirectory: projectRoot.path,
      environment: {
        ...Platform.environment,
        'FLUTTER_ROOT': flutterRoot.path,
      },
    );
    stdout.write(result.stdout);
    stderr.write(result.stderr);
    if (result.exitCode != 0) {
      throw StateError(
        'ohos hotfix pipeline ($mode) failed rc=${result.exitCode}',
      );
    }
  }

  static String _python3() {
    for (final name in ['python3', 'python']) {
      final r = Process.runSync('which', [name]);
      if (r.exitCode == 0) {
        final path = (r.stdout as String).trim();
        if (path.isNotEmpty) return path;
      }
    }
    return 'python3';
  }
}
