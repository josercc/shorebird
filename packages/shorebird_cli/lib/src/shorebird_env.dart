import 'dart:io' hide Platform;

import 'package:checked_yaml/checked_yaml.dart';
import 'package:cli_util/cli_util.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:pubspec_parse/pubspec_parse.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/config/shorebird_yaml.dart';
import 'package:shorebird_cli/src/json_output.dart';
import 'package:shorebird_cli/src/platform.dart';
import 'package:shorebird_cli/src/shorebird_cli_command_runner.dart';

/// Exception thrown when the FlutterPatch cache appears to be corrupted.
class CacheCorruptedException implements Exception {
  /// Creates a [CacheCorruptedException] explaining why the cache is
  /// considered corrupted via [reason] (a complete sentence).
  ///
  /// [remedy] is the advice shown after [reason]. It defaults to wiping the
  /// whole cache, which is the right answer only when nothing narrower is
  /// known: that wipe takes every installed Flutter revision with it, so a
  /// caller that can name a smaller repair should pass it.
  const CacheCorruptedException(
    this.reason, {
    this.remedy =
        'Your FlutterPatch installation may be corrupted. '
        "Try running 'flutterpatch cache clean' and retrying.",
  });

  /// Human-readable explanation of why the cache is considered corrupted.
  final String reason;

  /// Human-readable advice on how to recover.
  final String remedy;

  @override
  String toString() => '$reason $remedy';
}

/// A reference to a [ShorebirdEnv] instance.
final shorebirdEnvRef = create(ShorebirdEnv.new);

/// The [ShorebirdEnv] instance available in the current zone.
ShorebirdEnv get shorebirdEnv => read(shorebirdEnvRef);

/// {@template shorebird_env}
/// A class that provides access to shorebird environment metadata.
/// {@endtemplate}
class ShorebirdEnv {
  /// {@macro shorebird_env}
  const ShorebirdEnv({
    String? flutterRevisionOverride,
    String? flutterProjectRootOverride,
  }) : _flutterRevisionOverride = flutterRevisionOverride,
       _flutterProjectRootOverride = flutterProjectRootOverride;

  /// Copy the [ShorebirdEnv] and optionally override the flutter revision.
  ShorebirdEnv copyWith({String? flutterRevisionOverride}) => ShorebirdEnv(
    flutterRevisionOverride:
        flutterRevisionOverride ?? _flutterRevisionOverride,
  );

  final String? _flutterRevisionOverride;
  final String? _flutterProjectRootOverride;

  /// The application config directory for the Shorebird CLI.
  Directory get configDirectory {
    return Directory(applicationConfigHome(executableName));
  }

  /// The directory where shorebird logs are stored.
  Directory get logsDirectory {
    return Directory(p.join(configDirectory.path, 'logs'));
  }

  /// The root directory of the FlutterPatch / Shorebird install.
  ///
  /// Layouts:
  /// - Snapshot (dev / git install): `$ROOT/bin/cache/shorebird.snapshot`
  /// - Packaged AOT binary: `$ROOT/bin/flutterpatch[.exe]`
  /// - Override: `FLUTTERPATCH_ROOT` environment variable
  ///
  /// Packaged installs live under `~/.flutterpatch`. The old Shorebird
  /// `parent^3` snapshot heuristic applied to `$ROOT/bin/flutterpatch` lands
  /// on `$HOME` and then looks for `$HOME/bin/internal/flutter.version`. Prefer
  /// a root that actually contains the pin file when disambiguating.
  Directory get shorebirdRoot {
    final fromEnv = platform.environment['FLUTTERPATCH_ROOT'];
    if (fromEnv != null && fromEnv.trim().isNotEmpty) {
      return Directory(fromEnv.trim());
    }

    final fromScript = _rootFromExecutablePath(platform.script.toFilePath());
    if (_hasFlutterVersionPin(fromScript)) return fromScript;

    // Off-by-one from legacy parent^3 on `~/.flutterpatch/bin/<exe>` → `$HOME`.
    final nestedDefault = Directory(p.join(fromScript.path, '.flutterpatch'));
    if (_hasFlutterVersionPin(nestedDefault)) return nestedDefault;

    final home =
        platform.environment['HOME'] ?? platform.environment['USERPROFILE'];
    if (home != null && home.trim().isNotEmpty) {
      final defaultRoot = Directory(p.join(home.trim(), '.flutterpatch'));
      if (_hasFlutterVersionPin(defaultRoot)) return defaultRoot;
    }

    return fromScript;
  }

  /// Whether [root] looks like a FlutterPatch / Shorebird install.
  static bool _hasFlutterVersionPin(Directory root) {
    return File(
      p.join(root.path, 'bin', 'internal', 'flutter.version'),
    ).existsSync();
  }

  /// Derive install root from the running executable / snapshot path.
  static Directory _rootFromExecutablePath(String executablePath) {
    final scriptFile = File(executablePath);
    final scriptDir = scriptFile.parent;
    final scriptDirName = p.basename(scriptDir.path);
    final parentDir = scriptDir.parent;
    final parentName = p.basename(parentDir.path);

    // `$ROOT/bin/cache/<snapshot>` → ROOT is three levels up.
    if (scriptDirName == 'cache' && parentName == 'bin') {
      return parentDir.parent;
    }

    // `$ROOT/bin/flutterpatch[.exe]` → ROOT is parent of bin.
    if (scriptDirName == 'bin') {
      return parentDir;
    }

    // Legacy snapshot assumption.
    return Directory(scriptDir.parent.parent.parent.path);
  }

  /// Whether this install looks like a git checkout (dev / Shorebird-style).
  ///
  /// Packaged AOT installs from the website do not include `.git`.
  bool get isGitInstall {
    return Directory(p.join(shorebirdRoot.path, '.git')).existsSync();
  }

  /// The Shorebird engine revision.
  ///
  /// Prefers `bin/internal/engine.version` inside the active Flutter checkout.
  /// Falls back to a packaged pin next to `flutter.version` so
  /// `cache.updateAll` (patch artifact URLs) still works when the Flutter SDK
  /// has not been cloned yet — common after a local/packaged CLI install.
  String get shorebirdEngineRevision {
    final checkoutFile = File(
      p.join(flutterDirectory.path, 'bin', 'internal', 'engine.version'),
    );
    final packagedFile = File(
      p.join(shorebirdRoot.path, 'bin', 'internal', 'engine.version'),
    );
    for (final file in [checkoutFile, packagedFile]) {
      try {
        if (!file.existsSync()) continue;
        return file.readAsStringSync().trim();
      } on FileSystemException {
        continue;
      }
    }
    throw CacheCorruptedException(
      'Could not read ${checkoutFile.path}.',
      remedy:
          'Your FlutterPatch installation may be corrupted. '
          "Try running 'flutterpatch doctor' (installs the default Flutter "
          'SDK) and retrying.',
    );
  }

  /// File that pins the default Shorebird Flutter revision.
  File get flutterVersionFile {
    return File(
      p.join(shorebirdRoot.path, 'bin', 'internal', 'flutter.version'),
    );
  }

  /// Get the Shorebird Flutter revision.
  String get flutterRevision {
    if (_flutterRevisionOverride != null) return _flutterRevisionOverride;
    final file = flutterVersionFile;
    try {
      return file.readAsStringSync().trim();
    } on FileSystemException {
      throw CacheCorruptedException('Could not read ${file.path}.');
    }
  }

  /// Persist [revision] as the default Shorebird Flutter revision.
  ///
  /// Writes to [flutterVersionFile]. Does not install the SDK; callers that
  /// need a usable checkout should call `ShorebirdFlutter.installRevision`
  /// first.
  void setFlutterRevision(String revision) {
    final file = flutterVersionFile;
    file.parent.createSync(recursive: true);
    file.writeAsStringSync('$revision\n', flush: true);
  }

  /// Whether the project uses package:shorebird_code_push.
  bool get usesShorebirdCodePushPackage {
    final pubspec = getPubspecYaml();
    return pubspec?.dependencies.containsKey('shorebird_code_push') ?? false;
  }

  /// The root of the Shorebird-vended Flutter git checkout.
  Directory get flutterDirectory {
    return Directory(
      p.join(shorebirdRoot.path, 'bin', 'cache', 'flutter', flutterRevision),
    );
  }

  /// The Shorebird-vended Flutter binary.
  File get flutterBinaryFile {
    final flutter = platform.isWindows ? 'flutter.bat' : 'flutter';
    return File(p.join(flutterDirectory.path, 'bin', flutter));
  }

  /// The Shorebird-vended Dart binary.
  File get dartBinaryFile {
    final dart = platform.isWindows ? 'dart.bat' : 'dart';
    return File(p.join(flutterDirectory.path, 'bin', dart));
  }

  /// The Cocoapods lockfile for this project's iOS app.
  File get iosPodfileLockFile {
    return File(p.join(getFlutterProjectRoot()!.path, 'ios', 'Podfile.lock'));
  }

  /// The hash of the Podfile.lock file for this project's iOS app. Will be null
  /// if the file does not exist.
  String? get iosPodfileLockHash {
    if (!iosPodfileLockFile.existsSync()) return null;
    return sha256.convert(iosPodfileLockFile.readAsBytesSync()).toString();
  }

  /// The Cocoapods lockfile for this project's macOS app.
  File get macosPodfileLockFile {
    return File(p.join(getFlutterProjectRoot()!.path, 'macos', 'Podfile.lock'));
  }

  /// The hash of the Podfile.lock file for this project's macOS app. Will be
  /// null if the file does not exist.
  String? get macosPodfileLockHash {
    if (!macosPodfileLockFile.existsSync()) return null;
    return sha256.convert(macosPodfileLockFile.readAsBytesSync()).toString();
  }

  /// The build directory of the current shorebird project.
  Directory get buildDirectory {
    return Directory(p.join(getFlutterProjectRoot()!.path, 'build'));
  }

  /// Where the link supplement files are stored.
  // TODO(eseidel): Make this not iOS specific.
  Directory get iosSupplementDirectory =>
      Directory(p.join(buildDirectory.path, 'ios', 'shorebird'));

  /// The `shorebird.yaml` file for this project.
  File getShorebirdYamlFile({required Directory cwd}) {
    return File(p.join(cwd.path, 'shorebird.yaml'));
  }

  /// The `pubspec.yaml` file for this project.
  File getPubspecYamlFile({required Directory cwd}) {
    return File(p.join(cwd.path, 'pubspec.yaml'));
  }

  /// Finds nearest ancestor file
  /// relative to the [cwd] that satisfies [where].
  File? findNearestAncestor({
    required File? Function(String path) where,
    Directory? cwd,
  }) {
    Directory? prev;
    var dir = cwd ?? Directory.current;
    while (prev?.path != dir.path) {
      final file = where(dir.path);
      if (file?.existsSync() ?? false) return file;
      prev = dir;
      dir = dir.parent;
    }
    return null;
  }

  /// Returns the root directory of the nearest Shorebird project.
  Directory? getShorebirdProjectRoot() {
    final file = findNearestAncestor(
      where: (path) => getShorebirdYamlFile(cwd: Directory(path)),
    );
    if (file == null || !file.existsSync()) return null;
    return Directory(p.dirname(file.path));
  }

  /// Returns the root directory of the nearest Flutter project.
  Directory? getFlutterProjectRoot() {
    if (_flutterProjectRootOverride != null) {
      return Directory(_flutterProjectRootOverride);
    }
    final file = findNearestAncestor(
      where: (path) => getPubspecYamlFile(cwd: Directory(path)),
    );
    if (file == null || !file.existsSync()) return null;
    return Directory(p.dirname(file.path));
  }

  /// The `shorebird.yaml` file for this project, parsed into a [ShorebirdYaml]
  /// object.
  ///
  /// Returns `null` if the file does not exist.
  /// Throws a [ParsedYamlException] if the file exists but is invalid.
  ShorebirdYaml? getShorebirdYaml() {
    final root = getShorebirdProjectRoot();
    if (root == null) return null;
    final yaml = getShorebirdYamlFile(cwd: root).readAsStringSync();
    return checkedYamlDecode(yaml, (m) => ShorebirdYaml.fromJson(m!));
  }

  /// The `pubspec.yaml` file for this project, parsed into a [Pubspec] object.
  ///
  /// Returns `null` if the file does not exist.
  /// Throws a [ParsedYamlException] if the file exists but is invalid.
  Pubspec? getPubspecYaml() {
    final root = getFlutterProjectRoot();
    if (root == null) return null;
    try {
      final yaml = getPubspecYamlFile(cwd: root).readAsStringSync();
      return Pubspec.parse(yaml, lenient: true);
    } on Exception {
      return null;
    }
  }

  /// Whether the current project has a `shorebird.yaml` file.
  bool get hasShorebirdYaml => getShorebirdYaml() != null;

  /// Whether the current project has a `pubspec.yaml` file.
  bool get hasPubspecYaml => getPubspecYaml() != null;

  /// Whether the current project's `pubspec.yaml` file contains a reference to
  /// `shorebird.yaml` in its `assets` section.
  bool get pubspecContainsShorebirdYaml {
    final pubspec = getPubspecYaml();
    if (pubspec == null) return false;
    if (pubspec.flutter == null) return false;
    if (pubspec.flutter!['assets'] == null) return false;
    final assets = pubspec.flutter!['assets'] as List;
    return assets.contains('shorebird.yaml');
  }

  /// Returns the Android package name from the pubspec.yaml file of a Flutter
  /// module.
  String? get androidPackageName {
    final pubspec = getPubspecYaml();
    final module = pubspec?.flutter?['module'] as Map?;
    return module?['androidPackage'] as String?;
  }

  /// Whether the current project is a Flutter module (add-to-app).
  ///
  /// True when `pubspec.yaml` declares a `flutter > module` section.
  bool get isFlutterModule {
    final pubspec = getPubspecYaml();
    final module = pubspec?.flutter?['module'] as Map?;
    return module != null;
  }

  /// The base URL for the Shorebird auth service. Can be overridden with the
  /// `AUTH_SERVICE_URL` environment variable. Defaults to
  /// `https://auth.shorebird.dev`.
  Uri get authServiceUri => Uri.parse(
    platform.environment['AUTH_SERVICE_URL'] ?? 'https://auth.shorebird.dev',
  );

  /// The expected JWT issuer for Shorebird-issued tokens. Can be overridden
  /// with the `SHOREBIRD_JWT_ISSUER` environment variable. Defaults to
  /// `https://auth.shorebird.dev`.
  String get jwtIssuer =>
      platform.environment['SHOREBIRD_JWT_ISSUER'] ??
      'https://auth.shorebird.dev';

  /// Control API base URL from `shorebird.yaml` → `base_url` only.
  /// Returns null when the file or field is missing (no hardcoded default).
  Uri? get hostedUri {
    try {
      final baseUrl = getShorebirdYaml()?.baseUrl;
      if (baseUrl == null || baseUrl.trim().isEmpty) return null;
      return Uri.tryParse(baseUrl.trim());
    } on Exception {
      return null;
    }
  }

  /// Whether the CLI can accept user input via stdin.
  ///
  /// Returns `false` when stdin is not a terminal, when running on CI, or
  /// when the user has opted into non-interactive output via `--json`.
  bool get canAcceptUserInput =>
      stdin.hasTerminal && !isRunningOnCI && !isJsonMode;

  /// Whether platform.environment indicates that we are running on a CI
  /// platform. This implementation is intended to behave similar to the Flutter
  /// tool's:
  /// https://github.com/flutter/flutter/blob/0c10e1ca54ae74043909059e2ff56bf5dd0c3d23/packages/flutter_tools/lib/src/base/bot_detector.dart#L48-L69
  bool get isRunningOnCI =>
      platform.environment['BOT'] == 'true'
      // https://docs.travis-ci.com/user/environment-variables/#Default-Environment-Variables
      ||
      platform.environment['TRAVIS'] == 'true' ||
      platform.environment['CONTINUOUS_INTEGRATION'] == 'true' ||
      platform.environment.containsKey('CI') // Travis and AppVeyor
      // https://www.appveyor.com/docs/environment-variables/
      ||
      platform.environment.containsKey('APPVEYOR')
      // https://cirrus-ci.org/guide/writing-tasks/#environment-variables
      ||
      platform.environment.containsKey('CIRRUS_CI')
      // https://docs.aws.amazon.com/codebuild/latest/userguide/build-env-ref-env-vars.html
      ||
      (platform.environment.containsKey('AWS_REGION') &&
          platform.environment.containsKey('CODEBUILD_INITIATOR'))
      // https://wiki.jenkins.io/display/JENKINS/Building+a+software+project#Buildingasoftwareproject-belowJenkinsSetEnvironmentVariables
      ||
      platform.environment.containsKey('JENKINS_URL')
      // https://help.github.com/en/actions/configuring-and-managing-workflows/using-environment-variables#default-environment-variables
      ||
      platform.environment.containsKey('GITHUB_ACTIONS')
      // https://learn.microsoft.com/en-us/azure/devops/pipelines/build/variables?view=azure-devops&tabs=yaml
      ||
      platform.environment.containsKey('TF_BUILD');
}
