import 'dart:async';
import 'dart:io';

import 'package:mason_logger/mason_logger.dart';
import 'package:meta/meta.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/artifact_builder/artifact_builder.dart';
import 'package:shorebird_cli/src/artifact_builder/build_trace_session.dart';
import 'package:shorebird_cli/src/cache.dart';
import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/commands/release/release.dart';
import 'package:shorebird_cli/src/common_arguments.dart';
import 'package:shorebird_cli/src/config/config.dart';
import 'package:shorebird_cli/src/extensions/arg_results.dart';
import 'package:shorebird_cli/src/extensions/string.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/metadata/metadata.dart';
import 'package:shorebird_cli/src/ohos/ohos_build.dart';
import 'package:shorebird_cli/src/ota/ota.dart';
import 'package:shorebird_cli/src/platform.dart';
import 'package:shorebird_cli/src/platform/platform.dart';
import 'package:shorebird_cli/src/release_type.dart';
import 'package:shorebird_cli/src/shorebird_command.dart';
import 'package:shorebird_cli/src/shorebird_documentation.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_flutter.dart';
import 'package:shorebird_cli/src/shorebird_validator.dart';
import 'package:shorebird_cli/src/third_party/flutter_tools/lib/flutter_tools.dart';
import 'package:shorebird_cli/src/toolchain/flutterpatch_rc.dart';
import 'package:shorebird_cli/src/version.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';
import 'package:shorebird_code_push_protocol/shorebird_code_push_protocol.dart';

/// A function that resolves a [Releaser] for a given [ReleaseType].
typedef ResolveReleaser = Releaser Function(ReleaseType releaseType);

/// {@template release_command}
/// Creates a new app release for the specified platform(s).
/// {@endtemplate}
class ReleaseCommand extends ShorebirdCommand {
  /// {@macro release_command}
  ReleaseCommand({ResolveReleaser? resolveReleaser}) {
    _resolveReleaser = resolveReleaser ?? getReleaser;
    argParser
      ..addMultiOption(
        CommonArguments.dartDefineArg.name,
        help: CommonArguments.dartDefineArg.description,
      )
      ..addMultiOption(
        CommonArguments.dartDefineFromFileArg.name,
        help: CommonArguments.dartDefineFromFileArg.description,
      )
      ..addOption(
        'target',
        abbr: 't',
        help: 'The main entrypoint file of the application.',
      )
      ..addOption(
        'flavor',
        help: 'The product flavor to use when building the app.',
      )
      ..addOption(
        CommonArguments.buildNameArg.name,
        help: CommonArguments.buildNameArg.description,
        defaultsTo: CommonArguments.buildNameArg.defaultValue,
      )
      ..addOption(
        CommonArguments.buildNumberArg.name,
        help: CommonArguments.buildNumberArg.description,
        defaultsTo: CommonArguments.buildNumberArg.defaultValue,
      )
      ..addFlag(
        'codesign',
        help: 'Codesign the application bundle (iOS only).',
        defaultsTo: true,
      )
      ..addFlag(
        'dry-run',
        abbr: 'n',
        negatable: false,
        help: 'Validate but do not upload the release.',
      )
      ..addOption(
        CommonArguments.exportOptionsPlistArg.name,
        help: CommonArguments.exportOptionsPlistArg.description,
      )
      ..addOption(
        CommonArguments.exportMethodArg.name,
        allowed: ExportMethod.values.map((e) => e.argName),
        help: CommonArguments.exportMethodArg.description,
        allowedHelp: {
          for (final method in ExportMethod.values)
            method.argName: method.description,
        },
      )
      ..addOption(
        'flutter-version',
        defaultsTo: 'latest',
        help: '''
The Flutter version to use when building the app (e.g: 3.16.3).
This option also accepts Flutter commit hashes (e.g. 611a4066f1).
Defaults to "latest" which builds using the latest stable Flutter version.''',
      )
      ..addOption(
        'artifact',
        help:
            '''The type of artifact to generate. Only relevant for Android releases.''',
        allowed: ['aab', 'apk'],
        defaultsTo: 'aab',
        allowedHelp: {
          'aab': 'Android App Bundle',
          'apk': 'Android Package Kit',
        },
      )
      ..addMultiOption(
        'platforms',
        abbr: 'p',
        help: 'The platform(s) to build this release for.',
        allowed: ReleaseType.values.map((e) => e.cliName).toList(),
        // TODO(bryanoltman): uncomment this once https://github.com/dart-lang/args/pull/273 lands
        // mandatory: true.
      )
      ..addFlag(
        'split-per-abi',
        help:
            'Whether to split the APKs per ABIs (Android only). '
            'To learn more, see: https://developer.android.com/studio/build/configure-apk-splits#configure-abi-split',
        hide: true,
        negatable: false,
      )
      // Added for https://github.com/shorebirdtech/shorebird/issues/3223.
      // Can be removed fall 2026 or later.
      ..addFlag(
        'confirm',
        hide: true,
      )
      ..addOption(
        'release-version',
        help: '''
The version of the associated release (e.g. "1.0.0"). This should be the version
of the iOS app that is using this module. (aar and ios-framework only)''',
      )
      ..addOption(
        'from-release',
        help: '''
Clone artifacts from an existing release instead of rebuilding Flutter.
Use this when only the host app version changed (e.g. 1.0.0+1 → 1.0.0+2)
and Dart/Flutter code is unchanged. Requires --release-version.
Supported for aar and ios-framework only.''',
      )
      ..addOption(
        'artifact-hash',
        help: '''
With --from-release: require OTA baselines whose artifact_hash matches this
sha256 (hard-fail on mismatch). Used by metax cache promote / by-hash clone.''',
      )
      ..addOption(
        'source-patch-number',
        help: '''
With --from-release: clone OTA baselines that originated from this patch
number (origin=patch), then register them as release baselines on the new
version.''',
      )
      ..addMultiOption(
        'tags',
        help: '''
Custom labels for this release on the control plane (e.g. prod, test).
Comma-separated. Synced across platforms for the same --release-version.
Used by metax: market package → prod, otherwise → test.''',
      )
      ..addMultiOption(
        'target-platform',
        help: 'The target platform(s) for which the app is compiled.',
        defaultsTo: Arch.values.map((arch) => arch.targetPlatformCliArg),
        allowed: Arch.values.map((arch) => arch.targetPlatformCliArg),
      )
      ..addOption(
        CommonArguments.publicKeyArg.name,
        help: CommonArguments.publicKeyArg.description,
      )
      ..addOption(
        CommonArguments.publicKeyCmd.name,
        help: CommonArguments.publicKeyCmd.description,
      )
      ..addOption(
        CommonArguments.splitDebugInfoArg.name,
        help: CommonArguments.splitDebugInfoArg.description,
      )
      ..addFlag(
        CommonArguments.obfuscateArg.name,
        help: CommonArguments.obfuscateArg.description,
        negatable: false,
      )
      ..addFlag(
        'upload-baselines',
        negatable: false,
        help:
            'After a successful release, upload OTA snapshot and resource '
            'baselines for this platform (scan-assets + check-ota snapshot). '
            'Also enabled when shorebird.yaml has upload_baselines: true.',
      )
      ..addOption(
        'dd-max-bytes',
        defaultsTo: '10000',
        // Hidden from --help: changing this off the default is almost never
        // the right call for end users. The flag is here for internal
        // testing of the cascade limiter against patch flows.
        hide: true,
        help:
            'Dynamic Dispatch table cascade byte threshold. '
            'Functions whose transitive caller tree exceeds this many bytes '
            'are routed through the indirect dispatch table. '
            'Set to 0 to disable.',
      )
      ..addFlag(
        'skip-engine-update',
        negatable: false,
        help:
            'OHOS only: do not check/download the hotfix engine before '
            'building.',
      )
      ..addFlag(
        'force-engine-update',
        negatable: false,
        help:
            'OHOS only: re-download the hotfix engine even when the local '
            'rev already matches.',
      )
      ..addOption(
        'local-engine',
        help:
            'OHOS only: overlay a local engine build onto the Flutter-OH '
            'SDK cache before packaging (skips CDN). Accepts out/ab_dyn, '
            'ohos-arm64-release dir, libflutter.so, or .zip. '
            'Also: FLUTTERPATCH_LOCAL_ENGINE.',
      )
      ..addOption(
        'local-gen-snapshot',
        help:
            'OHOS only: host gen_snapshot matching --local-engine '
            '(default: <local-engine>/clang_arm64/gen_snapshot). '
            'Also: FLUTTERPATCH_LOCAL_GEN_SNAPSHOT.',
      );
  }

  late final ResolveReleaser _resolveReleaser;

  @override
  String get description =>
      'Creates a FlutterPatch release for the provided target platforms.';

  @override
  String get name => 'release';

  @override
  Future<int> run() async {
    if (results.releaseTypes.isEmpty) {
      logger.err(
        '''No platforms were provided. Use the --platforms argument to provide one or more platforms''',
      );
      return ExitCode.usage.code;
    }

    final releaserFutures = results.releaseTypes
        .map(_resolveReleaser)
        .map(createRelease);

    for (final future in releaserFutures) {
      await future;
    }

    return ExitCode.success.code;
  }

  /// Returns a [Releaser] for the given [ReleaseType].
  @visibleForTesting
  Releaser getReleaser(ReleaseType releaseType) {
    switch (releaseType) {
      case ReleaseType.aar:
        return AarReleaser(argResults: results, flavor: flavor, target: target);
      case ReleaseType.android:
        return AndroidReleaser(
          argResults: results,
          flavor: flavor,
          target: target,
        );
      case ReleaseType.ios:
        return IosReleaser(argResults: results, flavor: flavor, target: target);
      case ReleaseType.iosFramework:
        return IosFrameworkReleaser(
          argResults: results,
          flavor: flavor,
          target: target,
        );
      case ReleaseType.linux:
        return LinuxReleaser(
          argResults: results,
          flavor: flavor,
          target: target,
        );
      case ReleaseType.macos:
        return MacosReleaser(
          argResults: results,
          flavor: flavor,
          target: target,
        );
      case ReleaseType.windows:
        return WindowsReleaser(
          argResults: results,
          flavor: flavor,
          target: target,
        );
      case ReleaseType.ohos:
        return OhosReleaser(
          argResults: results,
          flavor: flavor,
          target: target,
        );
    }
  }

  /// Whether to prompt for confirmation before creating the release.
  bool get confirm => results['confirm'] == true;

  /// The shorebird app ID for the current project.
  String get appId => shorebirdEnv.getShorebirdYaml()!.getAppId(flavor: flavor);

  /// The build flavor, if provided.
  String? get flavor => results.findOption('flavor', argParser: argParser);

  /// The target script, if provided.
  String? get target => results.findOption('target', argParser: argParser);

  /// The flutter version specified.
  String get flutterVersionArg => results['flutter-version'] as String;

  /// Existing release version to clone artifacts from, if provided.
  String? get fromReleaseVersion => results['from-release'] as String?;

  /// Control-plane labels for this release (e.g. `prod`, `test`).
  List<String>? get releaseTags {
    if (!results.wasParsed('tags')) return null;
    final raw = results['tags'] as List<String>? ?? const <String>[];
    final tags = <String>[];
    final seen = <String>{};
    for (final entry in raw) {
      final tag = entry.trim();
      if (tag.isEmpty) continue;
      final key = tag.toLowerCase();
      if (!seen.add(key)) continue;
      tags.add(tag);
    }
    return tags;
  }

  /// Optional full-binary hash used to resolve OTA baselines when cloning.
  String? get artifactHash {
    final raw = results['artifact-hash'] as String?;
    final trimmed = raw?.trim();
    return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }

  /// Optional patch number whose full baselines should be cloned.
  int? get sourcePatchNumber {
    final raw = results['source-patch-number'] as String?;
    if (raw == null || raw.trim().isEmpty) return null;
    return int.tryParse(raw.trim());
  }

  /// The build name specified via `--build-name`.
  String? get buildName =>
      results[CommonArguments.buildNameArg.name] as String?;

  /// The build number specified via `--build-number.
  String? get buildNumber =>
      results[CommonArguments.buildNumberArg.name] as String?;

  /// The workflow to create a new release for a Shorebird app.
  ///
  /// Expectations for methods invoked by this command:
  ///  - They perform their own logging. If an error occurs, they are
  ///    responsible for properly logging the error, cleaning up running
  ///    [Progress]es, etc.
  ///  - They handle their own exceptions and exit with a non-zero exit code if
  ///    an error occurs *instead of* throwing an exception.
  @visibleForTesting
  Future<void> createRelease(Releaser releaser) async {
    await releaser.assertPreconditions();
    await assertArgsAreValid(releaser);

    try {
      await shorebirdValidator.validateFlavors(
        flavorArg: flavor,
        releasePlatform: releaser.releaseType.releasePlatform,
      );
    } on ValidationFailedException {
      throw ProcessExit(ExitCode.config.code);
    }

    await cache.updateAll();

    // This command handles logging, we don't need to provide our own
    // progress, error logs, etc.
    final app = await codePushClientWrapper.getApp(appId: appId);

    final fromRelease = fromReleaseVersion;
    if (fromRelease != null) {
      await createReleaseByCloning(
        releaser: releaser,
        app: app,
        fromReleaseVersion: fromRelease,
      );
      return;
    }

    final targetFlutterRevision = await resolveTargetFlutterRevision();
    try {
      await shorebirdFlutter.installRevision(revision: targetFlutterRevision);
    } on Exception {
      throw ProcessExit(ExitCode.software.code);
    }

    // If a user explicitly specified --build-name (and optionally
    // --build-number), we ensure that the version is releasable to avoid
    // unnecessarily waiting for a build.
    if (buildName != null) {
      final version = buildName!;
      await ensureVersionIsReleasable(
        version: buildNumber != null ? '$version+$buildNumber' : version,
        flutterRevision: targetFlutterRevision,
        releasePlatform: releaser.releaseType.releasePlatform,
      );
    }

    final releaseFlutterShorebirdEnv = shorebirdEnv.copyWith(
      flutterRevisionOverride: targetFlutterRevision,
    );
    return await runScoped(
      () async {
        await cache.updateAll();

        // Set up build tracing for this platform before any flutter build /
        // aot_tools / gen_snapshot call runs. Version-gated inside
        // prepareBuildTrace — a no-op on older Flutter pins. Finalized at
        // the end of finalizeRelease, after upload, so uploaded metadata
        // reflects the whole command.
        await artifactBuilder.prepareBuildTrace(
          platform: releaser.releaseType.releasePlatform.name,
        );

        final flutterVersionString = await _buildFlutterVersionLabel(releaser);
        logger.info(
          '''Building ${releaser.artifactDisplayName} with Flutter $flutterVersionString''',
        );
        final FileSystemEntity releaseArtifact;
        try {
          releaseArtifact = await releaser.buildReleaseArtifacts();
        } on ArtifactBuildException catch (e) {
          logger.err(e.message);
          if (!e.fixRecommendation.isNullOrEmpty) {
            logger.info(e.fixRecommendation);
          }
          throw ProcessExit(ExitCode.software.code);
        } on Exception catch (e) {
          logger.err('Failed to build release artifacts: $e');
          throw ProcessExit(ExitCode.software.code);
        }

        final releaseVersion = await releaser.getReleaseVersion(
          releaseArtifactRoot: releaseArtifact,
        );

        // Ensure we can create a release from what we've built.
        await ensureVersionIsReleasable(
          version: releaseVersion,
          flutterRevision: targetFlutterRevision,
          releasePlatform: releaser.releaseType.releasePlatform,
        );

        final dryRun = results['dry-run'] == true;
        if (dryRun) {
          logger
            ..info('No issues detected.')
            ..info('The server may enforce additional checks.');
          throw ProcessExit(ExitCode.success.code);
        }

        await printReleaseSummary(
          app: app,
          releaseVersion: releaseVersion,
          flutterVersion: targetFlutterRevision,
          releasePlatform: releaser.releaseType.releasePlatform,
          flutterVersionDisplay: flutterVersionString,
        );

        final release = await getOrCreateRelease(
          version: releaseVersion,
          releasePlatform: releaser.releaseType.releasePlatform,
          // Control-plane "Flutter version" pill — OHOS must not report the
          // Shorebird pin (e.g. 3.47.2) derived from flutterRevision.
          flutterVersion: releaser.releaseType == ReleaseType.ohos
              ? flutterVersionString
              : null,
        );
        await prepareRelease(release: release, releaser: releaser);
        await releaser.uploadReleaseArtifacts(release: release, appId: appId);
        await finalizeRelease(release: release, releaser: releaser);

        logger
          ..success('''

✅ Published Release ${release.version}!''')
          ..info(releaser.postReleaseInstructions);

        final shouldUploadBaselines =
            results['upload-baselines'] == true ||
            (shorebirdEnv.getShorebirdYaml()?.uploadBaselines ?? false);
        if (shouldUploadBaselines) {
          await _uploadReleaseBaselines(
            appId: appId,
            releaseVersion: release.version,
            platform: releaser.releaseType.releasePlatform.name,
            releaseId: release.id,
          );
        }

        printPatchInstructions(
          releaser: releaser,
          releaseVersion: releaseVersion,
          releaseType: releaser.releaseType,
          flavor: flavor,
          target: target,
        );
      },
      values: {shorebirdEnvRef.overrideWith(() => releaseFlutterShorebirdEnv)},
    );
  }

  /// Creates a release by cloning artifacts from [fromReleaseVersion].
  ///
  /// Skips the Flutter build. Intended for add-to-app (aar / ios-framework)
  /// when only the host native version changed.
  @visibleForTesting
  Future<void> createReleaseByCloning({
    required Releaser releaser,
    required AppMetadata app,
    required String fromReleaseVersion,
  }) async {
    final releasePlatform = releaser.releaseType.releasePlatform;
    final releaseVersion = results['release-version'] as String?;
    if (releaseVersion == null || releaseVersion.isEmpty) {
      logger.err('Missing required argument: --release-version');
      throw ProcessExit(ExitCode.usage.code);
    }

    if (releaseVersion == fromReleaseVersion) {
      logger.err(
        '--from-release must differ from --release-version '
        '($releaseVersion).',
      );
      throw ProcessExit(ExitCode.usage.code);
    }

    final sourceRelease = await codePushClientWrapper.getRelease(
      appId: appId,
      releaseVersion: fromReleaseVersion,
    );

    final sourceStatus = sourceRelease.platformStatuses[releasePlatform];
    if (sourceStatus != ReleaseStatus.active) {
      logger.err(
        '''
Source release $fromReleaseVersion has no active ${releasePlatform.name} artifacts
(status: ${sourceStatus?.name ?? 'missing'}).
Create a full release for $fromReleaseVersion first, or pick another --from-release.''',
      );
      throw ProcessExit(ExitCode.software.code);
    }

    final targetFlutterRevision = sourceRelease.flutterRevision;
    logger.info(
      '''
Cloning ${releaser.artifactDisplayName} artifacts from release ${lightCyan.wrap(fromReleaseVersion)}
→ ${lightCyan.wrap(releaseVersion)} (skipping Flutter build).
Also cloning OTA snapshot and resource config baselines when present.
Reuse your existing local ${lightCyan.wrap('release/')} artifacts in the host app; Flutter did not change.
''',
    );

    await ensureVersionIsReleasable(
      version: releaseVersion,
      flutterRevision: targetFlutterRevision,
      releasePlatform: releasePlatform,
    );

    final dryRun = results['dry-run'] == true;
    if (dryRun) {
      logger
        ..info('No issues detected.')
        ..info('The server may enforce additional checks.');
      throw ProcessExit(ExitCode.success.code);
    }

    final releaseFlutterShorebirdEnv = shorebirdEnv.copyWith(
      flutterRevisionOverride: targetFlutterRevision,
    );
    return await runScoped(
      () async {
        await printReleaseSummary(
          app: app,
          releaseVersion: releaseVersion,
          flutterVersion: targetFlutterRevision,
          releasePlatform: releasePlatform,
          fromReleaseVersion: fromReleaseVersion,
          flutterVersionDisplay: shorebirdFlutter.formatVersion(
            revision: sourceRelease.flutterRevision,
            version: sourceRelease.flutterVersion,
          ),
        );

        final release = await getOrCreateRelease(
          version: releaseVersion,
          releasePlatform: releasePlatform,
        );
        await prepareRelease(release: release, releaser: releaser);
        await codePushClientWrapper.cloneReleaseArtifacts(
          appId: appId,
          sourceReleaseId: sourceRelease.id,
          targetReleaseId: release.id,
          platform: releasePlatform,
          artifactHash: artifactHash,
          sourcePatchNumber: sourcePatchNumber,
          sourceReleaseVersion: fromReleaseVersion,
          // Patched promote must copy the full package; release-cache promote
          // may only have a contentHash for baselines and still clones release.
          requirePackageArtifact: sourcePatchNumber != null,
        );
        // Also copy OTA snapshot + resource config so check-ota / asset
        // diffs keep working against the new host-app version.
        // flutterpatch: ownership=FORK — from meta_ota
        await codePushClientWrapper.cloneReleaseBaselines(
          appId: appId,
          sourceReleaseVersion: fromReleaseVersion,
          targetReleaseVersion: releaseVersion,
          platform: releasePlatform.name,
          artifactHash: artifactHash,
          sourcePatchNumber: sourcePatchNumber,
        );
        await finalizeRelease(release: release, releaser: releaser);

        logger
          ..success('''

✅ Published Release ${release.version} (cloned from $fromReleaseVersion)!''')
          ..info(releaser.postReleaseInstructions);

        printPatchInstructions(
          releaser: releaser,
          releaseVersion: releaseVersion,
          releaseType: releaser.releaseType,
          flavor: flavor,
          target: target,
        );
      },
      values: {shorebirdEnvRef.overrideWith(() => releaseFlutterShorebirdEnv)},
    );
  }

  /// Validates arguments that are common to all release types.
  Future<void> assertArgsAreValid(Releaser releaser) async {
    results.assertAbsentOrValidPublicKeyOrCmd();

    final fromRelease = fromReleaseVersion;
    if (fromRelease != null) {
      if (!releaser.supportsCloneFromRelease) {
        logger.err(
          '''--from-release is only supported for aar and ios-framework releases.''',
        );
        throw ProcessExit(ExitCode.usage.code);
      }
      if (results.wasParsed('flutter-version') &&
          flutterVersionArg != 'latest') {
        logger.err(
          '''--flutter-version cannot be used with --from-release. The source release's Flutter revision is used.''',
        );
        throw ProcessExit(ExitCode.usage.code);
      }
      if (results.wasParsed(CommonArguments.obfuscateArg.name) &&
          results[CommonArguments.obfuscateArg.name] == true) {
        logger.err(
          '--obfuscate cannot be used with --from-release '
          '(no Flutter rebuild is performed).',
        );
        throw ProcessExit(ExitCode.usage.code);
      }
      if (results.wasParsed('artifact-hash') && artifactHash == null) {
        logger.err('--artifact-hash must be a non-empty sha256.');
        throw ProcessExit(ExitCode.usage.code);
      }
      if (results.wasParsed('source-patch-number') &&
          sourcePatchNumber == null) {
        logger.err('--source-patch-number must be an integer.');
        throw ProcessExit(ExitCode.usage.code);
      }
      // Skip Flutter-version minimum checks; the source release already
      // validated the Flutter pin used for these artifacts.
      await releaser.assertArgsAreValid();
      return;
    }

    if (results.wasParsed('artifact-hash') ||
        results.wasParsed('source-patch-number')) {
      logger.err(
        '--artifact-hash / --source-patch-number require --from-release.',
      );
      throw ProcessExit(ExitCode.usage.code);
    }

    final shorebirdYaml = shorebirdEnv.getShorebirdYaml();
    final hasPublicKey =
        results.wasParsed(CommonArguments.publicKeyArg.name) ||
        results.wasParsed(CommonArguments.publicKeyCmd.name);
    if (shorebirdYaml?.patchVerification != null && !hasPublicKey) {
      logger.warn(
        'patch_verification is set in shorebird.yaml but '
        'no public key was provided '
        '(--${CommonArguments.publicKeyArg.name} '
        'or --${CommonArguments.publicKeyCmd.name}).\n'
        'patch_verification configuration will have no effect.',
      );
    }

    final version = await shorebirdFlutter.resolveFlutterVersion(
      flutterVersionArg,
    );
    final minimumFlutterVersion = releaser.minimumFlutterVersion;
    if (minimumFlutterVersion != null &&
        version != null &&
        version < minimumFlutterVersion) {
      logger.err('''
At least Flutter $minimumFlutterVersion is required to release with `${releaser.releaseType.name}`.
For more information see: ${supportedFlutterVersionsUrl.toLink()}''');
      throw ProcessExit(ExitCode.usage.code);
    }

    // Ask the releaser to assert its own args are valid.
    await releaser.assertArgsAreValid();
  }

  /// Label shown in "Building … with Flutter …" logs.
  ///
  /// OHOS builds use the community Flutter-OH SDK (`flutter_ohos/<tag>`), not
  /// the Shorebird Flutter pin — printing the Shorebird version here misleads.
  Future<String> _buildFlutterVersionLabel(Releaser releaser) async {
    if (releaser.releaseType == ReleaseType.ohos) {
      final root = shorebirdEnv.getShorebirdProjectRoot();
      if (root != null) {
        return OhosBuildConfig.resolve(projectRoot: root).flutterVersionLabel;
      }
    }
    return shorebirdFlutter.getVersionAndRevision();
  }

  /// Determines which Flutter version to use for the release. This will be
  /// either the version specified by the user, the project `.flutterpatchrc`
  /// pin, or the global [shorebirdEnv] default. Will exit with
  /// [ExitCode.software] if the version specified by the user is not
  /// found/supported.
  Future<String> resolveTargetFlutterRevision() async {
    if (flutterVersionArg == 'latest') {
      final pinResolver = ShorebirdFlutterPinResolver();
      final projectRev = pinResolver.projectFlutterRevision();
      if (projectRev != null) return projectRev;

      final projectVersion = pinResolver.projectFlutterVersion();
      if (projectVersion != null) {
        return _resolveRevisionOrExit(projectVersion);
      }

      return shorebirdEnv.flutterRevision;
    }

    return _resolveRevisionOrExit(flutterVersionArg);
  }

  Future<String> _resolveRevisionOrExit(String versionArg) async {
    try {
      await shorebirdFlutter.ensureDefaultFlutterInstalled();
    } on Exception catch (error) {
      logger.err('Failed to install the default Flutter SDK.\n$error');
      throw ProcessExit(ExitCode.software.code);
    }

    // Fetch the latest remote refs so that release branch pointers
    // (e.g. flutter_release/3.38.5) are up to date.
    await shorebirdFlutter.fetchRemoteRefs();

    final String? revision;
    try {
      revision = await shorebirdFlutter.resolveFlutterRevision(versionArg);
    } on Exception catch (error) {
      logger.err('''
Unable to determine revision for Flutter version: $versionArg.
$error''');
      throw ProcessExit(ExitCode.software.code);
    }

    if (revision == null) {
      final openIssueLink = link(
        uri: Uri.parse(
          'https://github.com/josercc/shorebird/issues/new?assignees=&labels=feature&projects=&template=feature_request.md&title=feat%3A+',
        ),
        message: 'open an issue',
      );
      logger.err('''
Version $versionArg not found. Please $openIssueLink to request a new version.
Use `flutterpatch flutter versions list` to list available versions.
''');
      throw ProcessExit(ExitCode.software.code);
    }

    return revision;
  }

  /// Asserts that a release with version [version] can be released using
  /// flutter revision [flutterRevision]. If a release has already been
  /// published with the given [version] for the platform [releasePlatform], or
  /// if a release already exists with [version] but was compiled with a
  /// different Flutter revision, an error will be thrown.
  Future<void> ensureVersionIsReleasable({
    required String version,
    required String flutterRevision,
    required ReleasePlatform releasePlatform,
  }) async {
    final existingRelease = await codePushClientWrapper.maybeGetRelease(
      appId: appId,
      releaseVersion: version,
    );

    if (existingRelease != null) {
      codePushClientWrapper.ensureReleaseIsNotActive(
        release: existingRelease,
        platform: releasePlatform,
      );

      // All artifacts associated with a given release must be built
      // with the same Flutter revision.
      // Empty / legacy placeholder means control_api never persisted the
      // revision (pre-fix rows); allow and let registerRelease backfill.
      final existingRevision = existingRelease.flutterRevision.trim();
      final revisionUnknown =
          existingRevision.isEmpty || existingRevision == 'flutterpatch';
      if (!revisionUnknown && existingRevision != flutterRevision) {
        final flutterVersion = await shorebirdFlutter.getVersionForRevision(
          flutterRevision: flutterRevision,
        );

        final formattedCurrentReleaseVersion = shorebirdFlutter.formatVersion(
          revision: flutterRevision,
          version: flutterVersion,
        );

        final formattedExistingReleaseVersion = shorebirdFlutter.formatVersion(
          revision: existingRelease.flutterRevision,
          version: existingRelease.flutterVersion,
        );

        logger
          ..err('''
${styleBold.wrap(lightRed.wrap('A release with version $version already exists but was built using a different Flutter revision.'))}
''')
          ..info(
            '''

  Existing release built with: ${lightCyan.wrap(formattedExistingReleaseVersion)}
  Current release built with: ${lightCyan.wrap(formattedCurrentReleaseVersion)}

${styleBold.wrap(lightRed.wrap('All platforms for a given release must be built using the same Flutter revision.'))}

To resolve this issue, you can:
  * Re-run the release command with "${lightCyan.wrap('--flutter-version=${existingRelease.flutterRevision}')}".
  * Delete the existing release and re-run the release command with the desired Flutter version.
  * Bump the release version and re-run the release command with the desired Flutter version.''',
          );
        throw ProcessExit(ExitCode.software.code);
      }
    }
  }

  /// Prints a summary of the release to be created.
  Future<void> printReleaseSummary({
    required AppMetadata app,
    required String releaseVersion,
    required String flutterVersion,
    required ReleasePlatform releasePlatform,
    String? fromReleaseVersion,
    String? flutterVersionDisplay,
  }) async {
    final flutterVersionString =
        flutterVersionDisplay ??
        await shorebirdFlutter.getVersionAndRevision();
    final tags = releaseTags;
    // TODO(bryanoltman): include archs in the summary for android
    // (and other platforms?)
    final summary = [
      '''📱 App: ${lightCyan.wrap(app.displayName)} ${lightCyan.wrap('(${app.appId})')}''',
      if (flavor != null) '🍧 Flavor: ${lightCyan.wrap(flavor)}',
      '📦 Release Version: ${lightCyan.wrap(releaseVersion)}',
      if (fromReleaseVersion != null)
        '🧬 Cloned From: ${lightCyan.wrap(fromReleaseVersion)}',
      '🕹️  Platform: ${lightCyan.wrap(releasePlatform.name)}',
      '🐦 Flutter Version: ${lightCyan.wrap(flutterVersionString)}',
      if (tags != null && tags.isNotEmpty)
        '🏷️  Tags: ${lightCyan.wrap(tags.join(', '))}',
    ];

    logger.info('''

${styleBold.wrap(lightGreen.wrap(fromReleaseVersion != null ? '🚀 Ready to clone release artifacts!' : '🚀 Ready to create a new release!'))}

${summary.join('\n')}
''');

    if (confirm && shorebirdEnv.canAcceptUserInput) {
      if (!logger.confirm('Would you like to continue?', defaultValue: true)) {
        logger.info('Aborting.');
        throw ProcessExit(ExitCode.success.code);
      }
    }
  }

  /// Fetches the release with version [version] from the server or creates a
  /// new release if none exists.
  ///
  /// [flutterVersion] is stored as the human-readable Flutter version on the
  /// control plane. Pass the OHOS Flutter-OH pin for HarmonyOS releases.
  Future<Release> getOrCreateRelease({
    required String version,
    required ReleasePlatform releasePlatform,
    String? flutterVersion,
  }) async {
    final tags = releaseTags;
    final existing = await codePushClientWrapper.maybeGetRelease(
      appId: appId,
      releaseVersion: version,
    );
    final release =
        existing ??
        await codePushClientWrapper.createRelease(
          appId: appId,
          version: version,
          flutterRevision: shorebirdEnv.flutterRevision,
          flutterVersion: flutterVersion,
          platform: releasePlatform,
          tags: tags,
        );
    // Existing server rows: PATCH tags now. New releases carry tags on the
    // local cache and send them with createReleaseArtifact POSTs.
    if (tags != null && existing != null) {
      await codePushClientWrapper.setReleaseTags(
        appId: appId,
        releaseId: release.id,
        tags: tags,
        releaseVersion: version,
      );
    }
    return release;
  }

  /// Prepares the release by updating the release status to draft.
  Future<void> prepareRelease({
    required Release release,
    required Releaser releaser,
  }) async {
    await codePushClientWrapper.updateReleaseStatus(
      appId: appId,
      releaseId: release.id,
      platform: releaser.releaseType.releasePlatform,
      status: ReleaseStatus.draft,
    );
  }

  /// Finalizes the release by updating the status to active.
  Future<void> finalizeRelease({
    required Release release,
    required Releaser releaser,
  }) async {
    // Write the build-trace summary now, after the release artifact has been
    // uploaded, so aggregate timings reflect the full command. No-op when
    // tracing wasn't set up (older Flutter pin).
    artifactBuilder.writeBuildTraceSummary();

    final hasPublicKey =
        results.wasParsed(CommonArguments.publicKeyArg.name) ||
        results.wasParsed(CommonArguments.publicKeyCmd.name);
    final baseMetadata = UpdateReleaseMetadata(
      releasePlatform: releaser.releaseType.releasePlatform,
      flutterVersionOverride: flutterVersionArg,
      includesPublicKey: hasPublicKey,
      environment: BuildEnvironmentMetadata(
        flutterRevision: shorebirdEnv.flutterRevision,
        operatingSystem: platform.operatingSystem,
        operatingSystemVersion: platform.operatingSystemVersion,
        shorebirdVersion: packageVersion,
        shorebirdYaml: shorebirdEnv.getShorebirdYaml()!,
        usesShorebirdCodePushPackage: shorebirdEnv.usesShorebirdCodePushPackage,
      ),
      // Attach the build-trace summary if the build produced one.
      // Null for older Flutter pins without the --shorebird-trace flag
      // or when trace parsing failed; uploader sends null-as-omitted.
      buildTraceSummary: buildTraceSession.summary?.toJson(),
    );
    final updatedMetadata = await releaser.updatedReleaseMetadata(baseMetadata);
    await codePushClientWrapper.updateReleaseStatus(
      appId: appId,
      releaseId: release.id,
      platform: releaser.releaseType.releasePlatform,
      status: ReleaseStatus.active,
      metadata: updatedMetadata.toJson(),
    );
  }

  /// Uploads OTA snapshot + resource baselines after a successful release.
  // flutterpatch: ownership=FORK — from meta_ota
  Future<void> _uploadReleaseBaselines({
    required String appId,
    required String releaseVersion,
    required String platform,
    int? releaseId,
  }) async {
    final dirs = resolveProjectDirs(yaml: shorebirdEnv.getShorebirdYaml());
    final progress = logger.progress('Uploading OTA baselines');
    try {
      final client = codePushClientWrapper.codePushClient;
      String? artifactHash;
      if (releaseId != null) {
        artifactHash = await _primaryReleaseArtifactHash(
          appId: appId,
          releaseId: releaseId,
          platform: platform,
        );
      }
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
          origin: 'release',
          artifactHash: artifactHash,
        ),
      );
      await uploadReleaseResources(
        ResourceUploadOptions(
          appDir: dirs.flutter,
          releaseVersion: releaseVersion,
          client: client,
          appId: appId,
          platform: platform,
          origin: 'release',
          artifactHash: artifactHash,
        ),
      );
      progress.complete('Uploaded OTA snapshot + resource baselines');
    } on Exception catch (error) {
      progress.fail('Failed to upload baselines: $error');
      logger.info(
        '''
Release succeeded; re-run:
  flutterpatch upload-snapshot --version $releaseVersion --platform $platform
  flutterpatch upload-resources --version $releaseVersion --platform $platform''',
      );
    }
  }

  /// Picks a stable release artifact hash for baseline provenance.
  ///
  /// Prefers package-level archives (`aar` / `xcframework`) so the hash aligns
  /// with metax cache `contentHash` for host-app promote flows; falls back to
  /// the primary architecture blob.
  Future<String?> _primaryReleaseArtifactHash({
    required String appId,
    required int releaseId,
    required String platform,
  }) async {
    try {
      final artifacts = await codePushClientWrapper.codePushClient
          .getReleaseArtifacts(
        appId: appId,
        releaseId: releaseId,
      );
      if (artifacts.isEmpty) return null;
      final preferredArches = <String>[
        // Package-level first (aar / ios-framework promote).
        'aar',
        'xcframework',
        ...switch (platform) {
          'android' => ['aarch64'],
          'ios' || 'ios-framework' => ['aarch64'],
          'windows' => [primaryWindowsReleaseArtifactArch],
          'linux' => [primaryLinuxReleaseArtifactArch],
          'macos' => ['aarch64'],
          'ohos' => ['app', 'aarch64'],
          _ => <String>[],
        },
      ];
      ReleaseArtifact? match;
      for (final arch in preferredArches) {
        for (final artifact in artifacts) {
          if (artifact.arch == arch) {
            match = artifact;
            break;
          }
        }
        if (match != null) break;
      }
      final hash = (match ?? artifacts.first).hash.trim();
      return hash.isEmpty ? null : hash;
    } on Exception catch (error) {
      logger.detail('Could not resolve release artifact hash: $error');
      return null;
    }
  }

  /// Instructions explaining how to patch the release that was just created.
  void printPatchInstructions({
    required Releaser releaser,
    required String releaseVersion,
    required ReleaseType releaseType,
    String? flavor,
    String? target,
  }) {
    final baseCommand = [
      'flutterpatch patch',
      '--platforms=${releaseType.cliName}',
      if (flavor != null) '--flavor=$flavor',
      if (target != null) '--target=$target',
    ].join(' ');
    logger.info(
      '''To create a patch for this release, run ${lightCyan.wrap('$baseCommand --release-version=$releaseVersion')}''',
    );
  }
}
