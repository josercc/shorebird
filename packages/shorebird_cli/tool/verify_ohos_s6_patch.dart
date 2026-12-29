/// S6 patch-surface harness (no control-plane): read precheck JSON + OhosArchiveDiffer.
///
/// Usage:
///   VERIFY_DEMO_PROJECT=... dart run tool/verify_ohos_s6_patch.dart
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/archive_analysis/ohos_archive_differ.dart';
import 'package:shorebird_cli/src/ohos/ohos_build.dart';

Future<void> main() async {
  final demoPath = Platform.environment['VERIFY_DEMO_PROJECT']?.trim();
  if (demoPath == null || demoPath.isEmpty) {
    stderr.writeln('FAIL: set VERIFY_DEMO_PROJECT to Flutter-OH project root');
    exit(2);
  }
  final demo = Directory(demoPath);
  final cfg = OhosBuildConfig.resolve(projectRoot: demo);

  // --- precheck JSON (same file OhosPatcher reads) ---
  final report = cfg.precheckReport;
  if (report == null || !report.existsSync()) {
    stderr.writeln(
      'FAIL: missing precheck report at '
      '${cfg.flutterpatchOutDir.path}/precheck_patch_surface.json '
      '(or ohos.precheck_report)',
    );
    exit(1);
  }
  final json = jsonDecode(report.readAsStringSync()) as Map<String, dynamic>;
  final ipa = (json['ipa_risks'] as List?) ?? const [];
  final hard = (json['hard_blocks'] as List?) ?? const [];
  stdout.writeln('PASS precheck keys ipa=${ipa.length} hard=${hard.length}');
  for (final row in hard) {
    stdout.writeln('  hard: ${(row as Map)['message'] ?? row}');
  }
  for (final row in ipa) {
    stdout.writeln('  ipa: ${(row as Map)['message'] ?? row}');
  }

  // --- archive differ: new .app vs itself → no native/asset ---
  final localApp = cfg.outApp;
  if (localApp == null || !localApp.existsSync()) {
    stderr.writeln('FAIL: outApp missing under build/ohos/app/');
    exit(1);
  }
  const differ = OhosArchiveDiffer();
  final selfDiff = await differ.changedFiles(localApp.path, localApp.path);
  if (differ.containsPotentiallyBreakingNativeDiffs(selfDiff) ||
      differ.containsPotentiallyBreakingAssetDiffs(selfDiff)) {
    stderr.writeln('FAIL: self-diff reported breaking changes');
    exit(1);
  }
  stdout.writeln('PASS self-diff clean on ${localApp.path}');

  // Optional: compare against a reference .app if provided.
  final ref = Platform.environment['VERIFY_OHOS_REF_APP']?.trim();
  if (ref != null && ref.isNotEmpty && File(ref).existsSync()) {
    final cross = await differ.changedFiles(ref, localApp.path);
    stdout.writeln(
      'INFO cross-diff vs $ref: '
      'native=${differ.containsPotentiallyBreakingNativeDiffs(cross)} '
      'asset=${differ.containsPotentiallyBreakingAssetDiffs(cross)}',
    );
  }

  stdout.writeln('OK');
  // silence unused import if path only used above
  assert(p.equals(demo.path, cfg.projectRoot.path));
}
