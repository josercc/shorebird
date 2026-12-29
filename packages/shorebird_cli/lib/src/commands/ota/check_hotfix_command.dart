import 'dart:io';

import 'package:mason_logger/mason_logger.dart';
import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/config/config.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/ohos/ohos_hotfix_pipeline.dart';
import 'package:shorebird_cli/src/shorebird_command.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';

/// {@template check_hotfix_command}
/// `flutterpatch check-hotfix`
/// Scan a Flutter project for HarmonyOS hotfix unsupported / high-risk shapes.
/// {@endtemplate}
class CheckHotfixCommand extends ShorebirdCommand {
  /// {@macro check_hotfix_command}
  CheckHotfixCommand() {
    argParser
      ..addOption(
        'flutter',
        help:
            'Flutter project directory (contains pubspec.yaml / lib). '
            'Overrides shorebird.yaml `flutter`. '
            'Default: cwd (or shorebird.yaml `flutter`).',
      )
      ..addOption(
        'app-dir',
        help: 'Same as --flutter (compatibility with other commands).',
      )
      ..addOption(
        'out',
        abbr: 'o',
        help:
            'Markdown report path '
            '(default: <flutter>/build/ohos/flutterpatch/hotfix_check.md).',
      )
      ..addOption(
        'html',
        help:
            'HTML report path '
            '(default: <flutter>/build/ohos/flutterpatch/hotfix_check.html).',
      )
      ..addOption(
        'json',
        help:
            'JSON report path '
            '(default: <flutter>/build/ohos/flutterpatch/hotfix_check.json).',
      )
      ..addFlag(
        'no-html',
        negatable: false,
        help: 'Skip writing the HTML report.',
      )
      ..addFlag(
        'no-deps',
        negatable: false,
        help: 'Scan only the app tree (skip package_config dependencies).',
      )
      ..addFlag(
        'include-flutter-sdk',
        negatable: false,
        help: 'Also scan Flutter SDK packages (noisy; off by default).',
      )
      ..addOption(
        'kinds',
        help:
            'Comma filter of statuses to keep: '
            'IPA_RISK,ENGINE_LIMIT,UNVERIFIED,OUT_OF_SCOPE.',
      )
      ..addFlag(
        'strict',
        negatable: false,
        help:
            'Exit 1 when ENGINE_LIMIT or OUT_OF_SCOPE findings exist '
            '(CI-friendly).',
      )
      ..addFlag(
        'full-table',
        negatable: false,
        help:
            'Also print the full markdown table to the terminal '
            '(default: summary + file paths only).',
      );
  }

  @override
  String get name => 'check-hotfix';

  @override
  String get description =>
      'Scan a project for HarmonyOS hotfix unsupported / high-risk code '
      '(prints summary; writes md/html/json under build/ohos/flutterpatch).';

  @override
  Future<int> run() async {
    final yaml = shorebirdEnv.getShorebirdYaml();
    final dirs = resolveProjectDirs(
      flutterCli:
          (results['flutter'] as String?) ?? (results['app-dir'] as String?),
      yaml: yaml,
    );
    final flutterPath = p.normalize(dirs.flutter);
    final flutterDir = Directory(flutterPath);
    if (!flutterDir.existsSync()) {
      logger.err('Flutter project directory not found: $flutterPath');
      return ExitCode.usage.code;
    }
    final pubspec = File(p.join(flutterPath, 'pubspec.yaml'));
    if (!pubspec.existsSync()) {
      logger.err('Missing pubspec.yaml under: $flutterPath');
      return ExitCode.usage.code;
    }

    final toolRoot = OhosHotfixPipeline.resolveToolRoot();
    if (toolRoot == null) {
      logger.err(
        'OHOS hotfix tool root not found (scan_hotfix_unsupported.py).\n'
        'Expected tool/ohos_hotfix next to the CLI install '
        '(~/.flutterpatch/tool/ohos_hotfix), or set '
        'FLUTTERPATCH_OHOS_HOTFIX_HOME.',
      );
      return ExitCode.software.code;
    }

    final script = File(
      p.join(toolRoot.path, 'scripts', 'scan_hotfix_unsupported.py'),
    );
    if (!script.existsSync()) {
      logger.err('Missing scanner script: ${script.path}');
      return ExitCode.software.code;
    }

    final reportDir = Directory(
      p.join(flutterPath, 'build', 'ohos', 'flutterpatch'),
    );
    final outMd = _resolveOutPath(
      results['out'] as String?,
      fallback: p.join(reportDir.path, 'hotfix_check.md'),
    );
    final outHtml = _resolveOutPath(
      results['html'] as String?,
      fallback: p.join(reportDir.path, 'hotfix_check.html'),
    );
    final outJson = _resolveOutPath(
      results['json'] as String?,
      fallback: p.join(reportDir.path, 'hotfix_check.json'),
    );

    final python = _python3();
    final args = <String>[
      script.path,
      '--root',
      flutterPath,
      '--out',
      outMd,
      '--json',
      outJson,
      if (results['no-html'] == true) '--no-html' else ...['--html', outHtml],
      if (results['no-deps'] == true) '--no-deps',
      if (results['include-flutter-sdk'] == true) '--include-flutter-sdk',
      if (results['full-table'] != true) '--quiet-table',
      if (results['strict'] == true)
        ...['--fail-on', 'ENGINE_LIMIT,OUT_OF_SCOPE'],
    ];
    final kinds = (results['kinds'] as String?)?.trim();
    if (kinds != null && kinds.isNotEmpty) {
      args.addAll(['--kinds', kinds]);
    }

    logger.info('Scanning HarmonyOS hotfix surface: $flutterPath');
    final result = await Process.run(
      python,
      args,
      workingDirectory: flutterPath,
    );

    final stdoutText = (result.stdout as String?) ?? '';
    final stderrText = (result.stderr as String?) ?? '';
    if (stdoutText.isNotEmpty) {
      stdout.write(stdoutText.endsWith('\n') ? stdoutText : '$stdoutText\n');
    }
    if (stderrText.isNotEmpty) {
      stderr.write(stderrText.endsWith('\n') ? stderrText : '$stderrText\n');
    }

    if (result.exitCode == 0) {
      logger.success('Hotfix check finished.');
      logger.info('Reports:\n  md:   $outMd\n  json: $outJson');
      if (results['no-html'] != true) {
        logger.info('  html: $outHtml');
      }
      return ExitCode.success.code;
    }

    if (result.exitCode == 1 && results['strict'] == true) {
      logger.err(
        'Hotfix check failed (--strict): ENGINE_LIMIT / OUT_OF_SCOPE hits.',
      );
      logger.info('See reports:\n  md:   $outMd\n  json: $outJson');
      if (results['no-html'] != true) {
        logger.info('  html: $outHtml');
      }
      return ExitCode.software.code;
    }

    logger.err('Hotfix scanner exited with code ${result.exitCode}');
    return ExitCode.software.code;
  }

  String _resolveOutPath(String? cli, {required String fallback}) {
    final raw = cli?.trim();
    if (raw == null || raw.isEmpty) return p.normalize(fallback);
    return p.normalize(p.isAbsolute(raw) ? raw : p.join(Directory.current.path, raw));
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
