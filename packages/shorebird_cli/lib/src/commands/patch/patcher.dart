import 'dart:io';

import 'package:args/args.dart';
import 'package:crypto/crypto.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/code_signer.dart';
import 'package:shorebird_cli/src/common_arguments.dart';
import 'package:shorebird_cli/src/config/config.dart';
import 'package:shorebird_cli/src/deployment_track.dart';
import 'package:shorebird_cli/src/extensions/arg_results.dart';
import 'package:shorebird_cli/src/extensions/iterable.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/metadata/metadata.dart';
import 'package:shorebird_cli/src/ota/ota.dart';
import 'package:shorebird_cli/src/patch_diff_checker.dart';
import 'package:shorebird_cli/src/platform/platform.dart';
import 'package:shorebird_cli/src/release_type.dart';
import 'package:shorebird_cli/src/shorebird_documentation.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/third_party/flutter_tools/lib/flutter_tools.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';
import 'package:shorebird_code_push_protocol/shorebird_code_push_protocol.dart';

/// A full package artifact uploaded alongside a code-diff patch so a later
/// `--from-release --artifact-hash` can promote the patched binary.
class PatchPackageArtifact {
  /// Creates a package artifact descriptor.
  const PatchPackageArtifact({
    required this.path,
    required this.arch,
    required this.hash,
    this.notes,
  });

  /// Absolute path to the file to upload.
  final String path;

  /// Server arch key (`xcframework`, `aar`, `*_supplement`).
  final String arch;

  /// sha256 of [path] (must match metax `contentHash` for primary packages).
  final String hash;

  /// Optional notes stored on the patch row.
  final String? notes;
}

/// {@template patcher}
/// Platform-specific functionality to create a patch.
/// {@endtemplate}
abstract class Patcher {
  /// {@macro patcher}
  Patcher({
    required this.argParser,
    required this.argResults,
    required this.flavor,
    required this.target,
  });

  /// Link percentage below which a warning is issued.
  static const double linkPercentageWarningThreshold = 90;

  /// The standard link percentage warning.
  static String lowLinkPercentageWarning(double linkPercentage) {
    return '''
${lightCyan.wrap('flutterpatch patch')} was only able to share ${linkPercentage.toStringAsFixed(1)}% of Dart code with the released app.
This is unexpected, and means the application may execute slower than expected after patching.
Please reach out to us over Discord or Email for help.
More info: ${troubleshootingUrl.toLink()}.
''';
  }

  /// The parser for the arguments passed to the command.
  final ArgParser argParser;

  /// The arguments passed to the command.
  final ArgResults argResults;

  /// The flavor of the release, if any.
  final String? flavor;

  /// The target script to run, if any.
  final String? target;

  /// The path to the obfuscation map downloaded from the release, if any.
  /// Set by the patch command after downloading the map. Used by Apple
  /// patchers to pass obfuscation flags to gen_snapshot and the linker.
  String? obfuscationMapPath;

  /// Extra build arguments injected by the patch command. These are included
  /// in the Flutter build command args by patchers. Currently used to inject
  /// obfuscation flags when the release was built with obfuscation.
  List<String> extraBuildArgs = const [];

  /// Additional gen_snapshot arguments needed to match the release's
  /// obfuscation flags. Used by Apple patchers for [buildElfAotSnapshot]
  /// and linker calls.
  List<String> get obfuscationGenSnapshotArgs => [
    if (obfuscationMapPath != null) ...[
      '--obfuscate',
      '--load-obfuscation-map=$obfuscationMapPath',
      // --dwarf-stack-traces must match the release build so the patch
      // produces the same stack trace format for correct symbolication.
      // --split-debug-info already implies --dwarf-stack-traces, so we only
      // need to pass it as a standalone flag when split debug info isn't used.
      if (splitDebugInfoPath == null) '--dwarf-stack-traces',
      // Strip DWARF debug info so obfuscated snapshots don't leak the
      // identifiers that obfuscation was meant to hide.
      '--strip',
    ],
  ];

  /// The type of artifact we are creating a release for.
  ReleaseType get releaseType;

  /// The identifier used for the "primary" release artifact, usually a bundle.
  /// For example, 'aab' for Android, 'xcarchive' for iOS.
  String get primaryReleaseArtifactArch;

  /// The identifier used for any supplementary release artifacts.
  String? get supplementaryReleaseArtifactArch => null;

  /// The root directory of the current project.
  Directory get projectRoot => shorebirdEnv.getShorebirdProjectRoot()!;

  /// Asserts that the command can be run.
  Future<void> assertPreconditions();

  /// Asserts that the combination arguments passed to the command are valid.
  Future<void> assertArgsAreValid() async {}

  /// Compares the release and patch artifacts to determine if the patch can be
  /// cleanly applied to the release.
  Future<DiffStatus> assertUnpatchableDiffs({
    required ReleaseArtifact releaseArtifact,
    required File releaseArchive,
    required File patchArchive,
  });

  /// Builds the patch artifacts for the given platform. Returns the "primary"
  /// artifact for the platform (e.g. the AAB for Android, the IPA for iOS).
  Future<File> buildPatchArtifact({String? releaseVersion});

  /// Determines the release version from the provided app artifact.
  Future<String> extractReleaseVersionFromArtifact(File artifact);

  /// Creates the patch artifacts required to apply a patch to a release.
  Future<Map<Arch, PatchArtifactBundle>> createPatchArtifacts({
    required String appId,
    required int releaseId,
    required File releaseArtifact,
    Directory? supplementDirectory,
  });

  /// Updates the provided metadata to include patcher-specific fields.
  Future<CreatePatchMetadata> updatedCreatePatchMetadata(
    CreatePatchMetadata metadata,
  ) async {
    return metadata;
  }

  /// Uploads the patch artifacts to the CodePush server.
  // flutterpatch: ownership=FORK — optional changed_resources from meta_ota
  Future<void> uploadPatchArtifacts({
    required String appId,
    required int releaseId,
    required Map<String, dynamic> metadata,
    required Map<Arch, PatchArtifactBundle> artifacts,
    required DeploymentTrack track,
    String? releaseVersion,
  }) async {
    List<Map<String, dynamic>>? changedResources;
    List<Map<String, dynamic>>? resourcesInventory;
    String? configFingerprint;
    // Never bind the release baseline pack number here — control plane assigns
    // each patch its own resource_number. --resource-number remains an escape
    // hatch for legacy admin overrides only.
    int? resourceNumber;

    final assetsPath = _optionalString('assets');
    final baselinePath = _optionalString('baseline-assets');
    final hasExplicitAssetDiff =
        assetsPath != null &&
        assetsPath.isNotEmpty &&
        baselinePath != null &&
        baselinePath.isNotEmpty;

    if (hasExplicitAssetDiff) {
      final next = loadScannedAssetsFromFile(assetsPath);
      final baseline = loadScannedAssetsFromFile(baselinePath);
      final flutterDir = _flutterProjectDir;
      final ignore = FlutterPatchIgnore.load(flutterDir);
      final supported = SupportedResourceExtensions.load(flutterDir);
      final unsupported = FlutterPatchIgnore.loadUnsupported(flutterDir);
      final classified = diffAndClassifyScannedAssets(
        baseline: baseline,
        next: next,
        ignore: ignore,
        supported: supported,
        unsupported: unsupported,
      );
      _assertNoUnsupportedResourceChanges(classified);
      var changes = classified.hotChanges;
      if (changes.isNotEmpty && _shouldUploadChangedAssets) {
        logger.info('Uploading changed Flutter assets to control plane…');
        changes = await uploadChangedResourcesToControl(
          appDir: flutterDir,
          changes: changes,
          client: codePushClientWrapper.codePushClient,
          onLog: logger.detail,
        );
      }
      changedResources = [
        for (final c in changes) Map<String, dynamic>.from(c),
      ];
      resourcesInventory = [for (final r in next) r.toJson()];
      if (releaseVersion != null && releaseVersion.isNotEmpty) {
        configFingerprint = configFingerprintForResources(
          releaseVersion: releaseVersion,
          resources: next,
        );
      }
    } else if ((shorebirdEnv.getShorebirdYaml()?.uploadPatchResources ??
            false) &&
        releaseVersion != null &&
        releaseVersion.isNotEmpty) {
      final auto = await _resolveAutoPatchResources(
        appId: appId,
        releaseVersion: releaseVersion,
      );
      if (auto != null) {
        changedResources = auto.changedResources;
        resourcesInventory = auto.resources;
        configFingerprint = auto.configFingerprint;
      }
    }

    final resNumRaw = _optionalString('resource-number');
    if (resNumRaw != null && resNumRaw.trim().isNotEmpty) {
      resourceNumber = int.tryParse(resNumRaw.trim());
    }

    // Same changed_resources across successive patches is expected (each patch
    // owns its own table vs the release baseline). Warn only; do not abort.
    final forceDuplicate = _forceDuplicateResources;
    if (changedResources != null &&
        changedResources.isNotEmpty &&
        !forceDuplicate &&
        releaseVersion != null &&
        releaseVersion.isNotEmpty) {
      await _warnIfChangedResourcesAlreadyPublished(
        appId: appId,
        releaseVersion: releaseVersion,
        changedResources: changedResources,
        artifacts: artifacts,
      );
    }

    final configureWhitelist =
        argResults.wasParsed('whitelist') || _uniqueIds.isNotEmpty;
    if (configureWhitelist && _whitelistEnabled && _uniqueIds.isEmpty) {
      logger.warn(
        'Whitelist enabled with no --unique-ids: clients will skip this '
        'patch until allowlist IDs are added (server still serves the patch).',
      );
    }

    final patchNumber = await codePushClientWrapper.publishPatch(
      appId: appId,
      releaseId: releaseId,
      metadata: metadata,
      platform: releaseType.releasePlatform,
      track: track,
      patchArtifactBundles: artifacts,
      changedResources: changedResources,
      resources: resourcesInventory,
      resourceNumber: resourceNumber,
      configFingerprint: configFingerprint,
      force: forceDuplicate,
      whitelistEnabled: configureWhitelist ? _whitelistEnabled : null,
      uniqueIds: configureWhitelist ? _uniqueIds : null,
    );

    if (_shouldUploadPatchBaselines &&
        releaseVersion != null &&
        releaseVersion.isNotEmpty) {
      await _uploadPatchBaselines(
        appId: appId,
        releaseVersion: releaseVersion,
        patchNumber: patchNumber,
        artifacts: artifacts,
      );
    }

    if (releaseVersion != null && releaseVersion.isNotEmpty) {
      await _uploadPatchPackageArtifacts(
        appId: appId,
        releaseVersion: releaseVersion,
        patchNumber: patchNumber,
      );
    }
  }

  bool get _shouldUploadPatchBaselines {
    final yaml = shorebirdEnv.getShorebirdYaml();
    return (yaml?.uploadBaselines ?? false) ||
        (yaml?.uploadPatchResources ?? false);
  }

  /// Uploads full snapshot + resource baselines tagged as patch provenance.
  Future<void> _uploadPatchBaselines({
    required String appId,
    required String releaseVersion,
    required int patchNumber,
    required Map<Arch, PatchArtifactBundle> artifacts,
  }) async {
    final platform = releaseType.releasePlatform.name;
    final dirs = resolveProjectDirs(yaml: shorebirdEnv.getShorebirdYaml());
    final artifactHash =
        await resolvePackageBaselineHash() ??
        _primaryPatchArtifactHash(artifacts);
    final progress = logger.progress(
      'Uploading patch #$patchNumber OTA baselines',
    );
    try {
      final client = codePushClientWrapper.codePushClient;
      await uploadReleaseSnapshot(
        SnapshotUploadOptions(
          flutterDir: dirs.flutter,
          androidDir: dirs.android,
          iosDir: dirs.ios,
          ohosDir: dirs.ohos,
          releaseVersion: releaseVersion,
          client: client,
          appId: appId,
          platform: platform,
          origin: 'patch',
          patchNumber: patchNumber,
          artifactHash: artifactHash,
          notes: 'Patch #$patchNumber full baseline',
        ),
      );
      await uploadReleaseResources(
        ResourceUploadOptions(
          appDir: dirs.flutter,
          releaseVersion: releaseVersion,
          client: client,
          appId: appId,
          platform: platform,
          origin: 'patch',
          patchNumber: patchNumber,
          artifactHash: artifactHash,
          notes: 'Patch #$patchNumber full baseline',
        ),
      );
      progress.complete(
        'Uploaded patch #$patchNumber snapshot + resource baselines',
      );
    } on Exception catch (error) {
      progress.fail('Failed to upload patch baselines: $error');
      throw ProcessExit(ExitCode.software.code);
    }
  }

  String? _primaryPatchArtifactHash(Map<Arch, PatchArtifactBundle> artifacts) {
    if (artifacts.isEmpty) return null;
    final preferred = artifacts[Arch.arm64] ?? artifacts.values.first;
    final hash = preferred.hash.trim();
    return hash.isEmpty ? null : hash;
  }

  /// Package-level archive hash (aar / xcframework) for baseline provenance.
  ///
  /// Aligns with metax cache `contentHash` for host-app promote flows. Default
  /// is null; aar / ios-framework patchers override.
  Future<String?> resolvePackageBaselineHash() async => null;

  /// Full package files to upload after the code-diff patch (aar / xcframework
  /// + optional supplement). Default empty; aar / ios-framework override.
  Future<List<PatchPackageArtifact>> resolvePatchPackageArtifacts() async =>
      const [];

  /// Uploads full aar / xcframework package artifacts for promote-by-hash.
  Future<void> _uploadPatchPackageArtifacts({
    required String appId,
    required String releaseVersion,
    required int patchNumber,
  }) async {
    final packages = await resolvePatchPackageArtifacts();
    if (packages.isEmpty) return;

    final progress = logger.progress(
      'Uploading patch #$patchNumber full package artifact(s)',
    );
    final progressUpdater = ByteProgressUpdater(onUpdate: progress.update);
    try {
      final client = codePushClientWrapper.codePushClient;
      for (final package in packages) {
        final hash = package.hash.trim().isNotEmpty
            ? package.hash
            : sha256.convert(await File(package.path).readAsBytes()).toString();
        await client.uploadPatchPackageArtifact(
          appId: appId,
          releaseVersion: releaseVersion,
          platform: releaseType.releasePlatform,
          arch: package.arch,
          artifactPath: package.path,
          hash: hash,
          number: patchNumber,
          notes:
              package.notes ??
              'Patch #$patchNumber full package (${package.arch})',
          onUploadProgress: (event) {
            progressUpdater.report(
              label: 'Uploading ${event.label}',
              receivedBytes: event.sentBytes,
              totalBytes: event.totalBytes,
            );
          },
        );
        logger.detail(
          'Uploaded patch #$patchNumber ${package.arch} '
          '(hash=$hash, size=${await File(package.path).length()})',
        );
      }
      progress.complete(
        'Uploaded patch #$patchNumber full package '
        '(${packages.map((p) => p.arch).join(', ')})',
      );
    } on Exception catch (error) {
      progress.fail('Failed to upload patch package artifacts: $error');
      throw ProcessExit(ExitCode.software.code);
    }
  }

  bool get _forceDuplicateResources =>
      argResults.options.contains('force-duplicate-resources') &&
      argResults['force-duplicate-resources'] == true;

  /// Whether this patch upload enables the device allowlist gate.
  bool get _whitelistEnabled {
    if (argResults.wasParsed('whitelist')) {
      return argResults['whitelist'] == true;
    }
    // Passing --unique-ids without an explicit --no-whitelist turns the gate on.
    return _uniqueIds.isNotEmpty;
  }

  List<String> get _uniqueIds {
    if (!argResults.options.contains('unique-ids')) return const [];
    final raw = argResults['unique-ids'];
    if (raw is! List) return const [];
    final out = <String>[];
    final seen = <String>{};
    for (final item in raw) {
      final id = '$item'.trim();
      if (id.isEmpty || !seen.add(id)) continue;
      out.add(id);
    }
    return out;
  }

  /// Warns when a published patch already has the same [changedResources].
  ///
  /// Successive patches may share the same resource diff vs the release
  /// baseline (each still gets its own resource pack). Do not abort.
  Future<void> _warnIfChangedResourcesAlreadyPublished({
    required String appId,
    required String releaseVersion,
    required List<Map<String, dynamic>> changedResources,
    required Map<Arch, PatchArtifactBundle> artifacts,
  }) async {
    final client = codePushClientWrapper.codePushClient;
    final platform = releaseType.releasePlatform.name;
    final arches = artifacts.isEmpty
        ? const <String>['aarch64']
        : artifacts.values.map((b) => b.arch).toSet();
    for (final arch in arches) {
      final result = await client.comparePatchResources(
        appId: appId,
        releaseVersion: releaseVersion,
        platform: platform,
        arch: arch,
        changedResources: changedResources,
      );
      if (!result.duplicate) continue;
      final number = result.matchingPatchNumber;
      logger.warn(
        '当前变化配置与已发布补丁 #$number 相同；仍会为本补丁创建独立资源表。\n'
        '（相对 release 基线的 diff 可跨补丁重复。）',
      );
      return;
    }
  }

  /// Aborts when [classified] contains ignore-matched (non-hot-updatable) changes.
  void _assertNoUnsupportedResourceChanges(ResourceDiffResult classified) {
    if (!classified.hasUnsupported) return;
    logger.err(
      unsupportedResourceChangesMessage(classified.unsupportedChanges),
    );
    throw ProcessExit(ExitCode.software.code);
  }

  bool get _shouldUploadChangedAssets =>
      !argResults.options.contains('upload-assets') ||
      argResults['upload-assets'] != false;

  /// Flutter project directory from shorebird.yaml / cwd.
  String get _flutterProjectDir =>
      resolveProjectDirs(yaml: shorebirdEnv.getShorebirdYaml()).flutter;

  /// Scans local assets, diffs against the server resource baseline for
  /// [releaseVersion], and optionally uploads add/update files.
  ///
  /// Does **not** return the release baseline pack number — each patch's
  /// `resource_number` is assigned by the control plane.
  Future<
    ({
      List<Map<String, dynamic>> changedResources,
      List<Map<String, dynamic>> resources,
      String configFingerprint,
    })?
  >
  _resolveAutoPatchResources({
    required String appId,
    required String releaseVersion,
  }) async {
    final progress = logger.progress(
      'Resolving resource changes for $releaseVersion',
    );
    try {
      final platform = releaseType.releasePlatform.name;
      final client = codePushClientWrapper.codePushClient;
      final baseline = await fetchServerBaseline(
        client: client,
        appId: appId,
        releaseVersion: releaseVersion,
        platform: platform,
      );
      if (baseline.resourceAssets.isEmpty) {
        progress.fail(
          'No server resource baseline for $releaseVersion ($platform); '
          'skipping changed_resources. Run flutterpatch upload-resources '
          'after release, or set upload_baselines: true.',
        );
        return null;
      }

      final flutterDir = _flutterProjectDir;
      final ignore = FlutterPatchIgnore.load(flutterDir);
      final supported = SupportedResourceExtensions.load(flutterDir);
      final unsupported = FlutterPatchIgnore.loadUnsupported(flutterDir);
      final scanned = await scanFlutterAssets(
        appDir: flutterDir,
        releaseVersion: releaseVersion,
        ignore: ignore,
        supported: supported,
      );
      final classified = diffAndClassifyScannedAssets(
        baseline: baseline.resourceAssets,
        next: scanned.resources,
        ignore: ignore,
        supported: supported,
        unsupported: unsupported,
      );
      if (classified.hasUnsupported) {
        progress.fail(
          unsupportedResourceChangesMessage(classified.unsupportedChanges),
        );
        throw ProcessExit(ExitCode.software.code);
      }
      var changes = classified.hotChanges;
      if (changes.isNotEmpty && _shouldUploadChangedAssets) {
        logger.info('Uploading changed Flutter assets to control plane…');
        changes = await uploadChangedResourcesToControl(
          appDir: flutterDir,
          changes: changes,
          client: client,
          onLog: logger.detail,
        );
      }

      final fingerprint = configFingerprintForResources(
        releaseVersion: releaseVersion,
        resources: scanned.resources,
      );

      progress.complete(
        changes.isEmpty
            ? 'No resource changes vs server baseline '
                  '#${baseline.resourceNumber} '
                  '(empty table will be published as-is)'
            : 'Prepared ${changes.length} resource change(s) vs baseline '
                  '#${baseline.resourceNumber}',
      );
      // Always attach the baseline-relative list (may be empty). Empty means
      // a code-only patch with no hot assets vs the release baseline.
      return (
        changedResources: [
          for (final c in changes) Map<String, dynamic>.from(c),
        ],
        resources: [for (final r in scanned.resources) r.toJson()],
        configFingerprint: fingerprint,
      );
    } on ProcessExit {
      rethrow;
    } on Exception catch (error) {
      progress.fail('Failed to resolve patch resource changes: $error');
      logger.info(
        'Continuing patch publish without changed_resources. '
        'Re-run with --assets / --baseline-assets if needed.',
      );
      return null;
    }
  }

  /// Whether to allow changes in assets (--allow-asset-diffs).
  bool get allowAssetDiffs => argResults['allow-asset-diffs'] == true;

  /// Whether to allow changes in native code (--allow-native-diffs).
  bool get allowNativeDiffs => argResults['allow-native-diffs'] == true;

  /// Returns a function that signs data, or null if no signing is configured.
  Future<String> Function(String)? _resolveSigner() {
    final privateKeyFile = argResults.file(CommonArguments.privateKeyArg.name);
    if (privateKeyFile != null) {
      return (hash) async =>
          codeSigner.sign(message: hash, privateKeyPemFile: privateKeyFile);
    }

    final signCmd = argResults[CommonArguments.signCmd.name] as String?;
    if (signCmd != null) {
      return (hash) async {
        try {
          return await codeSigner.signWithCmd(data: hash, command: signCmd);
        } on ProcessException catch (e) {
          logger.err(
            'Failed to run --${CommonArguments.signCmd.name}: ${e.message}',
          );
          throw ProcessExit(ExitCode.software.code);
        } on FormatException catch (e) {
          logger.err(
            '--${CommonArguments.signCmd.name} produced invalid output: '
            '${e.message}',
          );
          throw ProcessExit(ExitCode.software.code);
        }
      };
    }

    return null;
  }

  String? _optionalString(String name) {
    if (!argResults.options.contains(name)) return null;
    return argResults[name] as String?;
  }

  /// Returns the public key PEM from the configured source, or null.
  Future<String?> _resolvePublicKeyPem() async {
    try {
      return await argResults.resolvePublicKeyPem();
    } on ProcessException catch (e) {
      logger.err(
        'Failed to run '
        '--${CommonArguments.publicKeyCmd.name}: ${e.message}',
      );
      throw ProcessExit(ExitCode.software.code);
    } on FormatException catch (e) {
      logger.err(
        '--${CommonArguments.publicKeyCmd.name} produced invalid output: '
        '${e.message}',
      );
      throw ProcessExit(ExitCode.software.code);
    }
  }

  /// Signs a hash using the configured signing method.
  ///
  /// Returns null if no signing is configured.
  Future<String?> signHash(String hash) async {
    final signer = _resolveSigner();
    if (signer == null) return null;

    final signature = await signer(hash);
    final publicKeyPem = await _resolvePublicKeyPem();

    if (publicKeyPem == null) {
      logger.err(
        'A public key is required for code signing. '
        'Provide --${CommonArguments.publicKeyArg.name} or '
        '--${CommonArguments.publicKeyCmd.name}.',
      );
      throw ProcessExit(ExitCode.usage.code);
    }

    if (!codeSigner.verify(
      message: hash,
      signature: signature,
      publicKeyPem: publicKeyPem,
    )) {
      logger.err(
        'Signature verification failed. The signature does not match '
        'the provided public key.',
      );
      throw ProcessExit(ExitCode.software.code);
    }

    return signature;
  }

  /// The link percentage for the generated patch artifact if applicable.
  /// Returns `null` if the platform does not use a linker or if the linking
  /// step has not yet been run.
  double? get linkPercentage => null;

  /// The value of `--split-debug-info-path` if specified.
  String? get splitDebugInfoPath {
    return argResults.findOption(
      CommonArguments.splitDebugInfoArg.name,
      argParser: argParser,
    );
  }

  /// The path to the output file for the debug info.
  static File get debugInfoFile {
    return File(p.join(shorebirdEnv.buildDirectory.path, 'patch-debug.zip'));
  }

  /// Extracts the --build-name and --build-number from the --release-version
  /// argument if it's provided. Given `--release-version=1.2.3+4`, this will
  /// return `['--build-name=1.2.3', '--build-number=4']`, with the intent that
  /// these values will be forwarded to the `flutter build` command.
  ///
  /// Because not all platform types support both --build-name and
  /// --build-number, this needs to be handled in the platform-specific
  /// patchers instead of at the patch command level.
  ///
  /// We do this because some platforms encode the build version in their
  /// binaries (Android does this with .dex files). If a release and a patch
  /// have different version numbers, our [PatchDiffChecker] to warn the user of
  /// native changes, even though the user may not have actually changed any
  /// code or dependencies.
  ///
  /// Context: https://github.com/shorebirdtech/shorebird/issues/2270
  List<String> buildNameAndNumberArgsFromReleaseVersion(
    String? releaseVersion,
  ) {
    if (releaseVersion == null || !releaseVersion.contains('+')) {
      return [];
    }

    // If the user provided --build-name or --build-number before the --, we
    // don't want to override them.
    if (argResults.options.containsAnyOf([
      CommonArguments.buildNameArg.name,
      CommonArguments.buildNumberArg.name,
    ])) {
      return [];
    }

    // If the user provided --build-name or --build-number after the --, we
    // don't want to override them.
    if (argResults.rest.any(
      (a) =>
          a.startsWith('--${CommonArguments.buildNameArg.name}') ||
          a.startsWith('--${CommonArguments.buildNumberArg.name}'),
    )) {
      return [];
    }

    final parts = releaseVersion.split('+');
    return ['--build-name=${parts[0]}', '--build-number=${parts[1]}'];
  }
}
