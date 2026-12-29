import 'dart:io';

import 'package:collection/collection.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/auth/auth.dart';
import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/common_arguments.dart';
import 'package:shorebird_cli/src/config/config.dart';
import 'package:shorebird_cli/src/doctor.dart';
import 'package:shorebird_cli/src/executables/executables.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/ohos/ohos_build.dart';
import 'package:shorebird_cli/src/ota/ignore_rules.dart';
import 'package:shorebird_cli/src/platform/platform.dart';
import 'package:shorebird_cli/src/pubspec_editor.dart';
import 'package:shorebird_cli/src/shorebird_command.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_validator.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';
import 'package:yaml_edit/yaml_edit.dart';

/// {@template init_command}
///
/// `flutterpatch init`
/// Initialize FlutterPatch.
/// {@endtemplate}
class InitCommand extends ShorebirdCommand {
  /// {@macro init_command}
  InitCommand() {
    argParser
      ..addFlag(
        'force',
        abbr: 'f',
        help: 'Initialize the app even if a "shorebird.yaml" already exists.',
        negatable: false,
      )
      ..addFlag(
        'ohos',
        help:
            'HarmonyOS-only init: skip Android/iOS gradle & flavor detection, '
            'infer bundleName from ohos/**/app.json5, and bind the ohos '
            'platform package. Reuses an existing app_id when shorebird.yaml '
            'already has one.',
        negatable: false,
      )
      ..addOption(
        'bundle-name',
        help:
            'HarmonyOS bundleName override for control-plane binding '
            '(only with --ohos). Defaults to bundleName in ohos/**/app.json5.',
      )
      ..addOption(
        'display-name',
        help:
            'The app name shown in the dashboard '
            '(defaults to the package name in pubspec.yaml). '
            'Must be between 1 and '
            '${CommonArguments.appDisplayNameMaxLength} characters.',
      )
      ..addOption(
        'base-url',
        help:
            'FlutterPatch control_api base URL written to shorebird.yaml '
            '(e.g. http://127.0.0.1:8080).',
      )
      ..addOption('organization-id', help: 'The organization ID to use.');
  }

  @override
  String get description =>
      'Initialize FlutterPatch. Add --ohos for HarmonyOS-only setup.';

  @override
  String get name => 'init';

  @override
  Future<int> run() async {
    try {
      if (!shorebirdEnv.hasPubspecYaml) {
        logger.err('''
Could not find a "pubspec.yaml".
Please make sure you are running "flutterpatch init" from within your Flutter project.
''');
        return ExitCode.noInput.code;
      }
    } on Exception catch (error) {
      logger.err('Error parsing "pubspec.yaml": $error');
      return ExitCode.software.code;
    }

    final projectRoot = shorebirdEnv.getFlutterProjectRoot()!;
    var baseUrl = results['base-url'] as String?;
    baseUrl ??= shorebirdEnv.getShorebirdYaml()?.baseUrl;
    if (baseUrl == null || baseUrl.trim().isEmpty) {
      if (!shorebirdEnv.canAcceptUserInput) {
        logger.err(
          'Missing --base-url. Pass the control_api URL '
          '(e.g. --base-url=http://127.0.0.1:8080).',
        );
        return ExitCode.usage.code;
      }
      baseUrl = logger.prompt(
        '${lightGreen.wrap('?')} FlutterPatch control_api base URL '
        '(e.g. http://127.0.0.1:8080):',
      );
    }
    baseUrl = baseUrl.trim();
    if (Uri.tryParse(baseUrl) == null) {
      logger.err('Invalid base URL: $baseUrl');
      return ExitCode.usage.code;
    }

    final force = results['force'] == true;

    // Capture before any write: hasShorebirdYaml reads the file, so a
    // freshly-created pending yaml must not count as "already initialized".
    final hadExistingYaml = shorebirdEnv.hasShorebirdYaml;
    final existing = shorebirdEnv.getShorebirdYaml();
    final existingBaseUrl = existing?.baseUrl?.trim();
    final existingAppId = existing?.appId.trim() ?? '';
    final existingIsPlaceholder =
        existingAppId.isEmpty || existingAppId == 'pending';

    // Write base_url before auth so:
    // 1) CodePushClient can resolve hostedUri
    // 2) a token saved via `account login --base-url=…` is picked up
    // 3) if auth fails, plain `account login` can use shorebird.yaml
    if (!hadExistingYaml) {
      _addShorebirdYamlToProject(
        projectRoot: projectRoot,
        appId: 'pending',
        baseUrl: baseUrl,
      );
    } else if (!force && (existingBaseUrl == null || existingBaseUrl.isEmpty)) {
      _patchShorebirdYaml(projectRoot: projectRoot, baseUrl: baseUrl);
    }

    // Credentials may have been loaded before yaml existed; refresh now.
    auth.reloadCredentials();

    try {
      await shorebirdValidator.validatePreconditions(
        checkUserIsAuthenticated: true,
      );
    } on PreconditionFailedException catch (e) {
      return e.exitCode.code;
    }

    final organizationMemberships = await codePushClientWrapper
        .getOrganizationMemberships();
    if (organizationMemberships.isEmpty) {
      logger.err(
        '''You do not have any organizations. This should never happen. Please contact us on Discord or send us an email at contact@shorebird.dev.''',
      );
      return ExitCode.software.code;
    }

    final Organization organization;
    final orgIdArg = results['organization-id'] as String?;
    if (orgIdArg != null) {
      final orgId = int.tryParse(orgIdArg);
      if (orgId == null) {
        logger.err('Invalid organization ID: "$orgIdArg"');
        return ExitCode.usage.code;
      }

      final organizationMembership = organizationMemberships.firstWhereOrNull(
        (o) => o.organization.id == orgId,
      );
      if (organizationMembership == null) {
        logger.err('Organization with ID "$orgId" not found.');
        _logAvailableOrganizations(organizationMemberships);
        return ExitCode.usage.code;
      }
      organization = organizationMembership.organization;
    } else if (organizationMemberships.length > 1) {
      if (!shorebirdEnv.canAcceptUserInput) {
        logger.err(
          'Multiple organizations found. '
          'Use --organization-id to specify one:',
        );
        _logAvailableOrganizations(organizationMemberships);
        return ExitCode.usage.code;
      }
      organization = logger.chooseOne(
        'Which organization should this app belong to?',
        choices: organizationMemberships.map((o) => o.organization).toList(),
        display: (o) => o.name,
        hint:
            'Pass --organization-id=<id> to select an organization without '
            'prompting.',
      );
    } else {
      organization = organizationMemberships.first.organization;
    }

    final isOhos = results['ohos'] == true;
    if (isOhos) {
      return _runOhosInit(
        projectRoot: projectRoot,
        baseUrl: baseUrl,
        organization: organization,
        force: force,
        hadExistingYaml: hadExistingYaml,
        existingIsPlaceholder: _isPlaceholderAppId(existingAppId),
        existingAppId: existingAppId,
      );
    }

    Set<String>? androidFlavors;
    Set<String>? iosFlavors;
    Set<String>? macosFlavors;
    var productFlavors = <String>{};
    final initializeGradleProgress = logger.progress('Initializing gradlew');
    final bool shouldStartGradleDaemon;
    try {
      shouldStartGradleDaemon = await _shouldStartGradleDaemon(
        projectRoot.path,
      );
    } on Exception {
      initializeGradleProgress.fail();
      logger.err('Unable to initialize gradlew.');
      return ExitCode.software.code;
    }
    initializeGradleProgress.complete();

    if (shouldStartGradleDaemon) {
      try {
        await gradlew.startDaemon(projectRoot.path);
      } on Exception {
        logger.err('Unable to start gradle daemon.');
        return ExitCode.software.code;
      }
    }

    final detectFlavorsProgress = logger.progress('Detecting product flavors');
    try {
      androidFlavors = await _maybeGetAndroidFlavors(projectRoot.path);
      iosFlavors = apple.flavors(platform: ApplePlatform.ios);
      macosFlavors = apple.flavors(platform: ApplePlatform.macos);
      productFlavors = <String>{
        if (androidFlavors != null) ...androidFlavors,
        if (iosFlavors != null) ...iosFlavors,
        if (macosFlavors != null) ...macosFlavors,
      };
      if (productFlavors.isEmpty) {
        detectFlavorsProgress.complete('No product flavors detected.');
      } else {
        detectFlavorsProgress.complete(
          '${productFlavors.length} product flavors detected:',
        );
        for (final flavor in productFlavors) {
          logger.info('  - $flavor');
        }
      }
    } on Exception catch (error) {
      detectFlavorsProgress.fail();
      logger.err('Unable to extract product flavors.\n$error');
      return ExitCode.software.code;
    }

    final shorebirdYaml = shorebirdEnv.getShorebirdYaml();
    final existingFlavors = shorebirdYaml?.flavors;
    Set<String> newFlavors;
    // Only treat as "add flavors to existing app" when the yaml was already
    // present before this run. A freshly-written pending yaml must not trigger
    // getApp('pending') when flavors are detected on a brand-new project.
    if (hadExistingYaml && !existingIsPlaceholder && existingFlavors != null) {
      final existingFlavorNames = existingFlavors.keys.toSet();
      newFlavors = productFlavors.difference(existingFlavorNames);
    } else if (hadExistingYaml &&
        !existingIsPlaceholder &&
        shorebirdYaml != null) {
      // Existing shorebird.yaml without flavors — treat all detected flavors
      // as new so they can be added without resetting the base app_id.
      newFlavors = productFlavors;
    } else {
      newFlavors = {};
    }

    // New flavors not being empty means that there is already an existing app
    // and we just need to add the new flavor entries.
    // If the --force flag is present, we will completely reinit the app and
    // don't care about which flavors are new.
    //
    // flutterpatch: ownership=FORK — control_api counts one quota slot per
    // app_id; extra flavors share that id and bind package names at upload.
    if (!force && newFlavors.isNotEmpty) {
      logger.info('New flavors detected: ${newFlavors.join(', ')}');
      final updateShorebirdYamlProgress = logger.progress(
        'Adding flavors to shorebird.yaml',
      );

      try {
        await codePushClientWrapper.getApp(appId: shorebirdYaml!.appId);
      } on Exception catch (e) {
        updateShorebirdYamlProgress.fail('Failed to get existing app info: $e');
        return ExitCode.software.code;
      }

      final flavorsToAppIds = Map<String, String>.from(
        shorebirdYaml.flavors ?? {},
      );
      for (final flavor in newFlavors) {
        flavorsToAppIds[flavor] = shorebirdYaml.appId;
      }
      _addShorebirdYamlToProject(
        projectRoot: projectRoot,
        appId: shorebirdYaml.appId,
        flavors: flavorsToAppIds,
        baseUrl: baseUrl,
      );
      updateShorebirdYamlProgress.complete('Flavors added to shorebird.yaml');
      return ExitCode.success.code;
    }

    // Existing, up-to-date shorebird.yaml: skip app creation and do not
    // overwrite the file. Still ensure local files that init owns.
    final yamlAlreadyCurrent =
        !force && hadExistingYaml && !existingIsPlaceholder;
    if (yamlAlreadyCurrent) {
      logger.info(
        'A "shorebird.yaml" file already exists and seems up-to-date. '
        'Skipping app creation. '
        'Run ${lightCyan.wrap('flutterpatch init --force')} to reinitialize.',
      );
    } else {
      final String appId;
      Map<String, String>? flavors;
      try {
        final displayName = _resolveDisplayName(force: force);
        if (displayName == null) {
          return ExitCode.usage.code;
        }
        // flutterpatch: ownership=FORK — one control-plane app for the project.
        // Product flavors share that app_id; package names auto-bind on upload.
        final app = await codePushClientWrapper.createApp(
          appName: displayName,
          organizationId: organization.id,
        );
        appId = app.id;
        if (productFlavors.isNotEmpty) {
          flavors = {
            for (final flavor in productFlavors) flavor: appId,
          };
        }
      } on Exception catch (error) {
        logger.err('$error');
        return ExitCode.software.code;
      }

      _addShorebirdYamlToProject(
        projectRoot: projectRoot,
        appId: appId,
        flavors: flavors,
        baseUrl: baseUrl,
      );
    }

    return _finishInit(
      projectRoot: projectRoot,
      yamlAlreadyCurrent: yamlAlreadyCurrent,
      createdApp: !yamlAlreadyCurrent,
    );
  }

  /// HarmonyOS-only init: no gradle / Apple flavors; bind ohos package.
  Future<int> _runOhosInit({
    required Directory projectRoot,
    required String baseUrl,
    required Organization organization,
    required bool force,
    required bool hadExistingYaml,
    required bool existingIsPlaceholder,
    required String existingAppId,
  }) async {
    final bundleName = OhosBuildConfig.resolveBundleName(
      projectRoot: projectRoot,
      explicit: results['bundle-name'] as String?,
    );
    if (bundleName == null || bundleName.isEmpty) {
      logger.err(
        'Missing HarmonyOS bundleName.\n'
        'Set ${lightCyan.wrap('bundleName')} in ohos/**/app.json5, or pass '
        '${lightCyan.wrap('--bundle-name=com.example.app.hm')} '
        '(or FLUTTERPATCH_OHOS_BUNDLE).',
      );
      return ExitCode.usage.code;
    }

    final reuseExisting =
        !force && hadExistingYaml && !existingIsPlaceholder;
    late final String appId;
    var createdApp = false;

    if (reuseExisting) {
      appId = existingAppId;
      logger.info(
        'Reusing existing app_id $appId for HarmonyOS '
        '(same control-plane app as Android/iOS; package names differ).',
      );
      try {
        await codePushClientWrapper.getApp(appId: appId);
      } on Exception catch (e) {
        logger.err('Failed to get existing app info: $e');
        return ExitCode.software.code;
      }
    } else {
      try {
        final displayName = _resolveDisplayName(force: force);
        if (displayName == null) {
          return ExitCode.usage.code;
        }
        final app = await codePushClientWrapper.createApp(
          appName: displayName,
          organizationId: organization.id,
        );
        appId = app.id;
        createdApp = true;
      } on Exception catch (error) {
        logger.err('$error');
        return ExitCode.software.code;
      }
    }

    // Runtime yaml only — toolchain pins live in .flutterpatchrc; bundleName
    // comes from ohos/**/app.json5 (not written here).
    _addShorebirdYamlToProject(
      projectRoot: projectRoot,
      appId: appId,
      baseUrl: baseUrl,
    );

    try {
      await codePushClientWrapper.createAppPlatform(
        appId: appId,
        platform: 'ohos',
        packageName: bundleName,
      );
    } on Exception catch (error) {
      logger.err('$error');
      return ExitCode.software.code;
    }

    return _finishInit(
      projectRoot: projectRoot,
      yamlAlreadyCurrent: reuseExisting && !createdApp,
      createdApp: createdApp,
      ohosBundleName: bundleName,
    );
  }

  /// Returns null when display name validation fails (error already logged).
  String? _resolveDisplayName({required bool force}) {
    final needsConfirmation = !force && shorebirdEnv.canAcceptUserInput;
    final pubspecName = shorebirdEnv.getPubspecYaml()!.name;
    var displayName = results['display-name'] as String?;
    displayName ??= needsConfirmation
        ? logger.prompt(
            '${lightGreen.wrap('?')} How should we refer to this app?',
            defaultValue: pubspecName,
            hint:
                'Pass --display-name=<name> to set the app name without '
                'prompting.',
          )
        : pubspecName;
    if (displayName.isEmpty ||
        displayName.length > CommonArguments.appDisplayNameMaxLength) {
      logger.err(
        'App display name must be between 1 and '
        '${CommonArguments.appDisplayNameMaxLength} characters.',
      );
      return null;
    }
    return displayName;
  }

  Future<int> _finishInit({
    required Directory projectRoot,
    required bool yamlAlreadyCurrent,
    required bool createdApp,
    String? ohosBundleName,
  }) async {
    final supportedResourcesFile = File(
      p.join(projectRoot.path, flutterPatchSupportedResourcesFileName),
    );
    final createdSupportedResources = !supportedResourcesFile.existsSync();
    ensureSupportedResourcesFile(projectRoot.path);

    final addedShorebirdYamlAsset = !shorebirdEnv.pubspecContainsShorebirdYaml;
    if (addedShorebirdYamlAsset) {
      pubspecEditor.addShorebirdYamlToPubspecAssets();
    }

    final String appLines;
    if (ohosBundleName != null) {
      appLines = createdApp
          ? '''
✅ A FlutterPatch app has been created.
✅ A "shorebird.yaml" has been written (app_id + base_url).
✅ HarmonyOS package "$ohosBundleName" bound on the control plane.'''
          : '''
✅ Existing app_id kept (HarmonyOS shares the Android/iOS control-plane app).
✅ HarmonyOS package "$ohosBundleName" bound on the control plane.''';
    } else if (yamlAlreadyCurrent) {
      appLines =
          '✅ Existing "shorebird.yaml" kept (app creation skipped).';
    } else {
      appLines = '''
✅ A FlutterPatch app has been created.
✅ A "shorebird.yaml" has been created (app_id + base_url).''';
    }
    final supportedLine = createdSupportedResources
        ? '✅ A ".flutterpatch-supported-resources" whitelist has been created.'
        : '✅ ".flutterpatch-supported-resources" already exists.';
    final pubspecLine = addedShorebirdYamlAsset
        ? '✅ The "pubspec.yaml" has been updated to include "shorebird.yaml" as an asset.'
        : '✅ "shorebird.yaml" is already listed in pubspec assets.';

    final releaseHint = ohosBundleName != null
        ? 'flutterpatch release --platforms=ohos'
        : 'flutterpatch release';
    final patchHint = ohosBundleName != null
        ? 'flutterpatch patch --platforms=ohos'
        : 'flutterpatch patch';

    logger.info(
      '''

${lightGreen.wrap('FlutterPatch initialized successfully!')}

$appLines
$supportedLine
$pubspecLine

Reference the following commands to get started:

📦 To create a new release use: "${lightCyan.wrap(releaseHint)}".
🚀 To push an update use: "${lightCyan.wrap(patchHint)}".

Auth (preferred): export ${lightCyan.wrap('FLUTTERPATCH_TOKEN')}=<token>
Or save a local token for this base_url: ${lightCyan.wrap('flutterpatch account login')}
''',
    );

    await doctor.runValidators(
      doctor.initAndDoctorValidators,
      applyFixes: true,
    );

    return ExitCode.success.code;
  }

  /// Local demo placeholders are not control-plane app ids.
  bool _isPlaceholderAppId(String appId) {
    final id = appId.trim();
    if (id.isEmpty || id == 'pending') return true;
    if (id.endsWith('-local')) return true;
    return false;
  }

  Future<bool> _shouldStartGradleDaemon(String projectPath) async {
    try {
      final isAvailable = await gradlew.isDaemonAvailable(projectPath);
      return !isAvailable;
    } on MissingAndroidProjectException {
      return false;
    }
  }

  Future<Set<String>?> _maybeGetAndroidFlavors(String projectPath) async {
    try {
      return await gradlew.productFlavors(projectPath);
    } on MissingAndroidProjectException {
      return null;
    }
  }

  ShorebirdYaml _addShorebirdYamlToProject({
    required String appId,
    required Directory projectRoot,
    required String baseUrl,
    Map<String, String>? flavors,
    Map<String, dynamic>? ohos,
  }) {
    if (shorebirdEnv.hasShorebirdYaml) {
      _patchShorebirdYaml(
        projectRoot: projectRoot,
        appId: appId,
        baseUrl: baseUrl,
        flavors: flavors,
        ohos: ohos,
      );
      return ShorebirdYaml(
        appId: appId,
        baseUrl: baseUrl,
        flavors: flavors,
        ohos: ohos,
      );
    }

    const content = '''
# FlutterPatch / OTA configuration. Checked into version control (not a secret).
app_id:

# control_api base URL (required for CLI + device updater).
base_url:

# After release: upload OTA snapshot + resource baselines for the platform.
# upload_baselines: true

# After patch: diff local assets vs server baseline and push changed_resources.
# upload_patch_resources: true

# Project directories for OTA scans (relative to this file, or absolute).
# Default flutter = directory where flutterpatch is run.
# upload-snapshot / check-ota also scan android + ios; upload-resources only
# needs flutter.
# flutter: .
# android: ./android
# ios: ./ios

# HarmonyOS bundleName is read from ohos/**/app.json5 (not configured here).
# Flutter SDK pins: .flutterpatchrc (flutterpatch flutter use --ohos).
''';

    final editor = YamlEditor(content)
      ..update(['app_id'], appId)
      ..update(['base_url'], baseUrl);

    if (flavors != null) editor.update(['flavors'], flavors);
    if (ohos != null) editor.update(['ohos'], ohos);

    shorebirdEnv
        .getShorebirdYamlFile(cwd: projectRoot)
        .writeAsStringSync(editor.toString());

    return ShorebirdYaml(
      appId: appId,
      baseUrl: baseUrl,
      flavors: flavors,
      ohos: ohos,
    );
  }

  /// Update keys on an existing `shorebird.yaml` without replacing the file.
  void _patchShorebirdYaml({
    required Directory projectRoot,
    String? appId,
    String? baseUrl,
    Map<String, String>? flavors,
    Map<String, dynamic>? ohos,
  }) {
    final file = shorebirdEnv.getShorebirdYamlFile(cwd: projectRoot);
    final editor = YamlEditor(file.readAsStringSync());
    if (appId != null) editor.update(['app_id'], appId);
    if (baseUrl != null) editor.update(['base_url'], baseUrl);
    if (flavors != null) editor.update(['flavors'], flavors);
    if (ohos != null) {
      // Merge so we do not wipe workspace / build_script / etc.
      final merged = <String, dynamic>{
        ...?shorebirdEnv.getShorebirdYaml()?.ohos,
        ...ohos,
      };
      editor.update(['ohos'], merged);
    }
    file.writeAsStringSync(editor.toString());
  }

  void _logAvailableOrganizations(
    List<OrganizationMembership> memberships,
  ) {
    logger.info('Available organizations:');
    for (final membership in memberships) {
      final org = membership.organization;
      logger.info('  ${org.name} (id: ${org.id})');
    }
  }
}
