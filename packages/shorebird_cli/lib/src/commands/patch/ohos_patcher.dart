import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:shorebird_cli/src/archive_analysis/ohos_archive_differ.dart';
import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/commands/patch/patcher.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/ohos/ohos_build.dart';
import 'package:shorebird_cli/src/ohos/ohos_engine_gate.dart';
import 'package:shorebird_cli/src/ohos/ohos_entitlement.dart';
import 'package:shorebird_cli/src/ohos/ohos_flutter.dart';
import 'package:shorebird_cli/src/patch_diff_checker.dart';
import 'package:shorebird_cli/src/platform/platform.dart';
import 'package:shorebird_cli/src/release_type.dart';
import 'package:shorebird_cli/src/shorebird_validator.dart';
import 'package:shorebird_cli/src/third_party/flutter_tools/lib/flutter_tools.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';

/// {@template ohos_patcher}
/// HarmonyOS patch: slim `hotfix.zip` (dbc bytecode) — Shorebird iOS mode
/// (changed functions → interpreter; rest stays on release AOT).
/// {@endtemplate}
class OhosPatcher extends Patcher {
  /// {@macro ohos_patcher}
  OhosPatcher({
    required super.argResults,
    required super.argParser,
    required super.flavor,
    required super.target,
  });

  File? _builtZip;

  @override
  ReleaseType get releaseType => ReleaseType.ohos;

  @override
  String get primaryReleaseArtifactArch => 'app';

  @override
  Future<void> assertPreconditions() async {
    try {
      await shorebirdValidator.validatePreconditions(
        checkUserIsAuthenticated: true,
        checkShorebirdInitialized: true,
      );
    } on PreconditionFailedException catch (e) {
      throw ProcessExit(e.exitCode.code);
    }
    await ensureOhosHotfixEntitledForProject();
    OhosBuildConfig.resolve(projectRoot: projectRoot);
    await ensureOhosEngineCurrentForProject(
      projectRoot: projectRoot,
      argResults: argResults,
    );
  }

  @override
  Future<DiffStatus> assertUnpatchableDiffs({
    required ReleaseArtifact releaseArtifact,
    required File releaseArchive,
    required File patchArchive,
  }) async {
    final cfg = OhosBuildConfig.resolve(projectRoot: projectRoot);

    // Prefer release .app vs newly built .app (same build that produced the
    // patch zip). Comparing release .app to hotfix.zip is meaningless.
    final builtApp = cfg.outApp;
    final localApp =
        (builtApp != null && builtApp.existsSync()) ? builtApp : null;
    DiffStatus status;
    if (localApp != null && releaseArchive.existsSync()) {
      status = await patchDiffChecker.confirmUnpatchableDiffsIfNecessary(
        localArchive: localApp,
        releaseArchive: releaseArchive,
        archiveDiffer: const OhosArchiveDiffer(),
        allowAssetChanges: allowAssetDiffs,
        allowNativeChanges: allowNativeDiffs,
      );
    } else {
      status = const DiffStatus(
        hasAssetChanges: false,
        hasNativeChanges: false,
      );
      logger.warn(
        'ohos: skipped archive native/asset diff '
        '(missing local ${cfg.outAppRel} or release archive)',
      );
    }

    _surfacePrecheckReport(cfg);
    _surfacePermissionDiff(releaseArchive, localApp);

    return status;
  }

  void _surfacePrecheckReport(OhosBuildConfig cfg) {
    final report = cfg.precheckReport;
    if (report == null) {
      logger.detail(
        'ohos precheck_report unset in shorebird.yaml (skip surface precheck)',
      );
      return;
    }
    if (!report.existsSync()) {
      logger.detail('ohos precheck report missing: ${report.path}');
      return;
    }
    try {
      final json =
          jsonDecode(report.readAsStringSync()) as Map<String, dynamic>;
      final ipa = (json['ipa_risks'] as List?) ?? const [];
      final hard = (json['hard_blocks'] as List?) ?? const [];
      for (final row in hard) {
        if (row is Map) {
          logger.err('ohos unsupported surface: ${row['message'] ?? row}');
        }
      }
      for (final row in ipa) {
        if (row is Map) {
          logger.warn('ohos IPA risk: ${row['message'] ?? row}');
        }
      }
      if (ipa.isEmpty && hard.isEmpty) {
        logger.info('ohos precheck: no IPA / unsupported-surface findings');
      }
    } on Object catch (e) {
      logger.warn('ohos precheck report unreadable: $e');
    }
  }

  void _surfacePermissionDiff(File releaseArchive, File? localApp) {
    if (localApp == null || !localApp.existsSync()) return;
    if (!releaseArchive.existsSync()) return;
    final oldPerms = OhosArchiveDiffer.permissionKeysFromApp(releaseArchive);
    final newPerms = OhosArchiveDiffer.permissionKeysFromApp(localApp);
    final added = newPerms.difference(oldPerms);
    final removed = oldPerms.difference(newPerms);
    if (added.isEmpty && removed.isEmpty) return;
    logger.warn(
      'ohos permissions changed (not patchable; ship a new store package):\n'
      '  added: ${added.isEmpty ? '(none)' : added.join(', ')}\n'
      '  removed: ${removed.isEmpty ? '(none)' : removed.join(', ')}',
    );
    if (!allowNativeDiffs) {
      throw UnpatchableChangeException();
    }
  }

  @override
  Future<File> buildPatchArtifact({String? releaseVersion}) async {
    final cfg = OhosBuildConfig.resolve(projectRoot: projectRoot);
    // Host Dart SDK download is its own step — do not hide under Building.
    await ohosFlutter.ensureHostDartSdk(cfg.flutterSdkRoot);
    final progress = logger.progress('Building ohos patch (hotfix.zip)');
    try {
      // Full compile so hotfix_module / animal changes are picked up.
      _builtZip = await cfg.buildPatchZip();
      progress.complete('Built ${_builtZip!.path}');
    } on Object catch (e) {
      progress.fail('$e');
      throw ProcessExit(ExitCode.software.code);
    }
    return _builtZip!;
  }

  @override
  Future<String> extractReleaseVersionFromArtifact(File artifact) async {
    return OhosBuildConfig.readVersionFromApp(artifact);
  }

  @override
  Future<Map<Arch, PatchArtifactBundle>> createPatchArtifacts({
    required String appId,
    required int releaseId,
    required File releaseArtifact,
    Directory? supplementDirectory,
  }) async {
    final zip = _builtZip;
    if (zip == null || !zip.existsSync()) {
      logger.err('ohos hotfix.zip missing');
      throw ProcessExit(ExitCode.software.code);
    }
    final bytes = await zip.readAsBytes();
    final hash = sha256.convert(bytes).toString();
    final hashSignature = await signHash(hash);
    return {
      Arch.arm64: PatchArtifactBundle(
        arch: Arch.arm64.arch,
        path: zip.path,
        hash: hash,
        size: bytes.length,
        hashSignature: hashSignature,
      ),
    };
  }
}
