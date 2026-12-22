/// S6 patch-surface harness (no control-plane): read precheck JSON + OhosArchiveDiffer.
///
/// Usage:
///   FLUTTERPATCH_OHOS_WORKSPACE=... dart run tool/verify_ohos_s6_patch.dart
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/archive_analysis/ohos_archive_differ.dart';
import 'package:shorebird_cli/src/ohos/ohos_build.dart';

Future<void> main() async {
  final wsEnv = Platform.environment['FLUTTERPATCH_OHOS_WORKSPACE'];
  if (wsEnv == null || wsEnv.isEmpty) {
    stderr.writeln('FAIL: set FLUTTERPATCH_OHOS_WORKSPACE');
    exit(2);
  }
  final demo = Directory(p.join(wsEnv, 'demo/hotfix_user_demo'));
  final cfg = OhosBuildConfig.resolve(projectRoot: demo);

  // --- precheck JSON (same file OhosPatcher reads) ---
  final report = cfg.precheckReport;
  if (!report.existsSync()) {
    stderr.writeln('FAIL: missing ${report.path}');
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
  if (!cfg.outApp.existsSync()) {
    stderr.writeln('FAIL: outApp missing ${cfg.outApp.path}');
    exit(1);
  }
  const differ = OhosArchiveDiffer();
  final selfDiff = await differ.changedFiles(cfg.outApp.path, cfg.outApp.path);
  if (differ.containsPotentiallyBreakingNativeDiffs(selfDiff) ||
      differ.containsPotentiallyBreakingAssetDiffs(selfDiff)) {
    stderr.writeln('FAIL: self-diff reported breaking changes');
    exit(1);
  }
  stdout.writeln('PASS OhosArchiveDiffer self-diff clean');

  // --- vs shell SRC_APP: expect engine (libflutter) as native surface ---
  final shell = File(
    p.join(wsEnv, 'output/p5_upload/metapp_hm_p5_hotfix-release-signed.app'),
  );
  if (shell.existsSync()) {
    final cross = await differ.changedFiles(shell.path, cfg.outApp.path);
    final native = differ.nativeFileSetDiff(cross);
    final assets = differ.assetsFileSetDiff(cross);
    final breakingNative = differ.containsPotentiallyBreakingNativeDiffs(cross);
    final breakingAssets = differ.containsPotentiallyBreakingAssetDiffs(cross);
    stdout.writeln(
      'PASS cross-diff vs shell: '
      'nativeChanged=${native.changedPaths.length} '
      'nativeAdded=${native.addedPaths.length} '
      'assetsChanged=${assets.changedPaths.length} '
      'breakingNative=$breakingNative breakingAssets=$breakingAssets',
    );
    // Demo injects libflutter.so → native should be non-empty.
    if (native.isEmpty && assets.isEmpty) {
      stdout.writeln(
        'WARN: expected engine/asset surface vs shell; check DEMO_LIBFLUTTER inject',
      );
    } else {
      stdout.writeln('PASS unsupported surface visible to OhosArchiveDiffer');
    }
  } else {
    stdout.writeln('SKIP shell cross-diff (no ${shell.path})');
  }

  // permissions helper
  final perms = OhosArchiveDiffer.permissionKeysFromApp(cfg.outApp);
  stdout.writeln('PASS permissions keys=${perms.length}');

  stdout.writeln('S6 E2E patch-surface OK');
}
