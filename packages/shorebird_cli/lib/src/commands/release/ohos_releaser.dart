import 'dart:io';

import 'package:mason_logger/mason_logger.dart';
import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/commands/release/releaser.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/ohos/ohos_build.dart';
import 'package:shorebird_cli/src/ohos/ohos_engine_gate.dart';
import 'package:shorebird_cli/src/ohos/ohos_entitlement.dart';
import 'package:shorebird_cli/src/ohos/ohos_flutter.dart';
import 'package:shorebird_cli/src/release_type.dart';
import 'package:shorebird_cli/src/shorebird_validator.dart';
import 'package:shorebird_cli/src/third_party/flutter_tools/lib/flutter_tools.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';

/// {@template ohos_releaser}
/// HarmonyOS release: AOT host `.app` (Shorebird iOS mode on device).
///
/// Build uses the project-rooted [OhosBuildConfig]: OHOS-pinned
/// `flutter build app --release` (artifacts under `build/ohos/app/`).
/// {@endtemplate}
class OhosReleaser extends Releaser {
  /// {@macro ohos_releaser}
  OhosReleaser({
    required super.argResults,
    required super.flavor,
    required super.target,
  });

  File? _builtApp;

  @override
  ReleaseType get releaseType => ReleaseType.ohos;

  @override
  String get supplementPlatformSubdir => 'ohos';

  @override
  String get supplementArtifactArch => 'ohos_supplement';

  @override
  String get artifactDisplayName => 'HarmonyOS app';

  @override
  Future<void> assertArgsAreValid() async {}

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
  Future<FileSystemEntity> buildReleaseArtifacts() async {
    final cfg = OhosBuildConfig.resolve(projectRoot: projectRoot);
    // Host Dart SDK download is its own step — do not hide under Building.
    await ohosFlutter.ensureHostDartSdk(cfg.flutterSdkRoot);
    final progress = logger.progress('Building ohos release (.app)');
    try {
      // Match Android/iOS forwarding: only pass --build-name/--build-number
      // when the user explicitly set them. Otherwise Flutter reads pubspec.yaml
      // (`version: x.y.z+N` → versionName/versionCode). The CLI default
      // build-number "1.0" must NOT be forwarded — OHOS strips non-digits so
      // "1.0" becomes versionCode 10 and collides with prior releases.
      _builtApp = await cfg.buildReleaseApp(
        versionName: argResults.wasParsed('build-name')
            ? argResults['build-name'] as String?
            : null,
        versionCode: argResults.wasParsed('build-number')
            ? argResults['build-number'] as String?
            : null,
      );
      progress.complete('Built ${_builtApp!.path}');
    } on Object catch (e) {
      progress.fail('$e');
      throw ProcessExit(ExitCode.software.code);
    }
    return _builtApp!;
  }

  @override
  Future<String> getReleaseVersion({
    required FileSystemEntity releaseArtifactRoot,
  }) async {
    final app = releaseArtifactRoot is File ? releaseArtifactRoot : _builtApp;
    if (app == null || !app.existsSync()) {
      throw StateError('ohos release .app missing');
    }
    return OhosBuildConfig.readVersionFromApp(app);
  }

  @override
  String get postReleaseInstructions => '''

HarmonyOS release artifact: ${_builtApp?.path ?? '(see build output)'}.

Preview on a connected device:
  flutterpatch preview --platforms=ohos --release-version=<version>

Or upload to AGC App Test, then:
  flutterpatch patch --platforms=ohos --release-version=<version>
''';

  @override
  Future<void> uploadReleaseArtifacts({
    required Release release,
    required String appId,
  }) async {
    final app = _builtApp;
    if (app == null || !app.existsSync()) {
      logger.err('No ohos .app to upload');
      throw ProcessExit(ExitCode.software.code);
    }
    final cfg = OhosBuildConfig.resolve(projectRoot: projectRoot);
    await codePushClientWrapper.createOhosReleaseArtifacts(
      appId: appId,
      releaseId: release.id,
      appPath: app.path,
      packageName: cfg.bundleName,
    );
  }
}
