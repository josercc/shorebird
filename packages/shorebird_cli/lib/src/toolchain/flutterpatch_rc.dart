import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:yaml/yaml.dart';

/// Filename for the project-level Flutter toolchain pin (FVM-style).
const flutterpatchRcFileName = '.flutterpatchrc';

/// Project-level Flutter / OHOS toolchain pins.
///
/// Checked into git. Machine-local SDK paths live under `.flutterpatch/`
/// (symlinks) and `~/.flutterpatch/bin/cache/`, not in this file.
class FlutterpatchRc {
  /// Creates a project pin document.
  const FlutterpatchRc({
    this.flutter,
    this.flutterRevision,
    this.ohos,
  });

  /// Parses a JSON map (from `.flutterpatchrc`).
  factory FlutterpatchRc.fromJson(Map<String, dynamic> json) {
    final ohosRaw = json['ohos'];
    return FlutterpatchRc(
      flutter: _nonEmptyString(json['flutter']),
      flutterRevision: _nonEmptyString(
        json['flutter_revision'] ?? json['flutterRevision'],
      ),
      ohos: ohosRaw is Map
          ? FlutterpatchRcOhos.fromJson(Map<String, dynamic>.from(ohosRaw))
          : null,
    );
  }

  /// Android/iOS Shorebird Flutter version label (e.g. `3.27.4`).
  final String? flutter;

  /// Resolved Shorebird Flutter git revision for [flutter], when known.
  final String? flutterRevision;

  /// HarmonyOS Flutter-OH pin.
  final FlutterpatchRcOhos? ohos;

  /// Empty pin document.
  static const empty = FlutterpatchRc();


  /// JSON suitable for writing `.flutterpatchrc`.
  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      if (flutter != null) 'flutter': flutter,
      if (flutterRevision != null) 'flutter_revision': flutterRevision,
      if (ohos != null && !ohos!.isEmpty) 'ohos': ohos!.toJson(),
    };
  }

  /// Whether no pins are set.
  bool get isEmpty =>
      (flutter == null || flutter!.isEmpty) &&
      (flutterRevision == null || flutterRevision!.isEmpty) &&
      (ohos == null || ohos!.isEmpty);

  /// Copy with selective overrides.
  FlutterpatchRc copyWith({
    String? flutter,
    String? flutterRevision,
    FlutterpatchRcOhos? ohos,
    bool clearFlutter = false,
    bool clearFlutterRevision = false,
    bool clearOhos = false,
  }) {
    return FlutterpatchRc(
      flutter: clearFlutter ? null : (flutter ?? this.flutter),
      flutterRevision: clearFlutterRevision
          ? null
          : (flutterRevision ?? this.flutterRevision),
      ohos: clearOhos ? null : (ohos ?? this.ohos),
    );
  }

  static String? _nonEmptyString(Object? value) {
    final text = value?.toString().trim();
    if (text == null || text.isEmpty) return null;
    return text;
  }
}

/// HarmonyOS section of [.flutterpatchrc].
class FlutterpatchRcOhos {
  /// Creates an OHOS pin section.
  const FlutterpatchRcOhos({
    this.flutter,
    this.engineRevision,
  });

  /// Parses OHOS JSON object.
  factory FlutterpatchRcOhos.fromJson(Map<String, dynamic> json) {
    return FlutterpatchRcOhos(
      flutter: FlutterpatchRc._nonEmptyString(json['flutter']),
      engineRevision: FlutterpatchRc._nonEmptyString(
        json['engine_revision'] ?? json['engineRevision'],
      ),
    );
  }

  /// OHOS Flutter pin / community tag / pin id.
  final String? flutter;

  /// Optional locked ohos-engine revision.
  final String? engineRevision;


  /// JSON object for the `ohos` key.
  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      if (flutter != null) 'flutter': flutter,
      if (engineRevision != null) 'engine_revision': engineRevision,
    };
  }

  /// Whether no OHOS pins are set.
  bool get isEmpty =>
      (flutter == null || flutter!.isEmpty) &&
      (engineRevision == null || engineRevision!.isEmpty);

  /// Copy with selective overrides.
  FlutterpatchRcOhos copyWith({
    String? flutter,
    String? engineRevision,
    bool clearFlutter = false,
    bool clearEngineRevision = false,
  }) {
    return FlutterpatchRcOhos(
      flutter: clearFlutter ? null : (flutter ?? this.flutter),
      engineRevision: clearEngineRevision
          ? null
          : (engineRevision ?? this.engineRevision),
    );
  }
}

/// Read / write / discover `.flutterpatchrc` (project toolchain pins).
class FlutterpatchRcStore {
  /// Creates a store.
  FlutterpatchRcStore();

  /// File name constant (for tests / docs).
  static const fileName = flutterpatchRcFileName;

  /// Best-effort project root from ShorebirdEnv (Flutter then Shorebird).
  Directory? _envProjectRoot() {
    try {
      return shorebirdEnv.getFlutterProjectRoot() ??
          shorebirdEnv.getShorebirdProjectRoot();
    } on Object {
      return null;
    }
  }

  /// Finds the nearest `.flutterpatchrc` walking up from [cwd].
  File? findFile({Directory? cwd}) {
    return _findNearestFile(
      cwd: cwd ?? _envProjectRoot(),
      name: flutterpatchRcFileName,
    );
  }

  /// Project directory that owns the nearest `.flutterpatchrc`, if any.
  Directory? findProjectRoot({Directory? cwd}) {
    final file = findFile(cwd: cwd);
    if (file == null) return null;
    return Directory(p.dirname(file.path));
  }

  /// Directory where `flutter use` should write `.flutterpatchrc`.
  ///
  /// Prefers the Flutter project (`pubspec.yaml`), then Shorebird project
  /// (`shorebird.yaml`). When [cwd] is null, uses [ShorebirdEnv] project
  /// roots (avoids walking into an unrelated monorepo `pubspec.yaml`).
  Directory? resolveWritableProjectRoot({Directory? cwd}) {
    if (cwd == null) {
      return _envProjectRoot();
    }

    final pubspec = _findNearestFile(cwd: cwd, name: 'pubspec.yaml');
    if (pubspec != null) {
      return Directory(p.dirname(pubspec.path));
    }

    final yaml = _findNearestFile(cwd: cwd, name: 'shorebird.yaml');
    if (yaml != null) {
      return Directory(p.dirname(yaml.path));
    }
    return null;
  }

  static File? _findNearestFile({required String name, Directory? cwd}) {
    if (cwd == null) return null;
    Directory? prev;
    var dir = cwd;
    while (prev?.path != dir.path) {
      final file = File(p.join(dir.path, name));
      if (file.existsSync()) return file;
      prev = dir;
      dir = dir.parent;
    }
    return null;
  }

  /// Loads the nearest `.flutterpatchrc`, or [FlutterpatchRc.empty].
  FlutterpatchRc load({Directory? cwd}) {
    final file = findFile(cwd: cwd);
    if (file == null || !file.existsSync()) return FlutterpatchRc.empty;
    return loadFile(file);
  }

  /// Loads a specific `.flutterpatchrc` file.
  FlutterpatchRc loadFile(File file) {
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return FlutterpatchRc.empty;
      return FlutterpatchRc.fromJson(Map<String, dynamic>.from(decoded));
    } on Object {
      return FlutterpatchRc.empty;
    }
  }

  /// Writes [rc] to `[projectRoot]/.flutterpatchrc` (pretty JSON + newline).
  File write({
    required Directory projectRoot,
    required FlutterpatchRc rc,
  }) {
    final file = File(p.join(projectRoot.path, flutterpatchRcFileName));
    const encoder = JsonEncoder.withIndent('  ');
    file.writeAsStringSync('${encoder.convert(rc.toJson())}\n', flush: true);
    return file;
  }

  /// Ensures `.flutterpatch/<linkName>` points at [sdkRoot].
  void ensureSdkSymlink({
    required Directory projectRoot,
    required Directory sdkRoot,
    required String linkName,
  }) {
    final dir = Directory(p.join(projectRoot.path, '.flutterpatch'))
      ..createSync(recursive: true);
    final linkPath = p.join(dir.path, linkName);
    final link = Link(linkPath);
    if (link.existsSync()) {
      link.deleteSync();
    } else if (FileSystemEntity.typeSync(linkPath) !=
        FileSystemEntityType.notFound) {
      // Replace a leftover directory/file with a symlink.
      final entity = FileSystemEntity.typeSync(linkPath) ==
              FileSystemEntityType.directory
          ? Directory(linkPath)
          : File(linkPath);
      entity.deleteSync(recursive: true);
    }
    link.createSync(sdkRoot.absolute.path);
  }
}

/// Resolves which OHOS Flutter pin string to use (project → global → legacy).
class OhosFlutterPinResolver {
  /// Creates a resolver.
  OhosFlutterPinResolver({
    FlutterpatchRcStore? store,
    OhosFlutterGlobalPins? globalPins,
  }) : _store = store ?? FlutterpatchRcStore(),
       _globalPins = globalPins ?? OhosFlutterGlobalPins();

  final FlutterpatchRcStore _store;
  final OhosFlutterGlobalPins _globalPins;

  /// Resolution result with source label for logging.
  ({String? version, String source}) resolve({Directory? cwd}) {
    final fromEnv =
        Platform.environment['FLUTTERPATCH_OHOS_FLUTTER_VERSION']?.trim();
    if (fromEnv != null && fromEnv.isNotEmpty) {
      return (version: fromEnv, source: 'env');
    }

    final rc = _store.load(cwd: cwd);
    final fromRc = rc.ohos?.flutter?.trim();
    if (fromRc != null && fromRc.isNotEmpty) {
      return (version: fromRc, source: 'project');
    }

    final fromGlobal = _globalPins.currentVersion;
    if (fromGlobal != null && fromGlobal.isNotEmpty) {
      return (version: fromGlobal, source: 'global');
    }

    final legacy = _legacyYamlFlutterVersion(cwd: cwd);
    if (legacy != null) {
      return (version: legacy, source: 'shorebird.yaml(deprecated)');
    }

    return (version: null, source: 'default');
  }

  /// Optional engine revision lock from project rc or legacy yaml.
  String? resolveEngineRevision({Directory? cwd}) {
    final fromEnv =
        Platform.environment['FLUTTERPATCH_OHOS_ENGINE_REVISION']?.trim();
    if (fromEnv != null && fromEnv.isNotEmpty) return fromEnv;

    final fromRc = _store.load(cwd: cwd).ohos?.engineRevision?.trim();
    if (fromRc != null && fromRc.isNotEmpty) return fromRc;

    return _legacyYamlEngineRevision(cwd: cwd);
  }

  /// Optional flutter root from env only (never from shorebird.yaml).
  String? resolveFlutterRootArg() {
    final fromEnv = Platform.environment['FLUTTER_ROOT']?.trim();
    if (fromEnv != null && fromEnv.isNotEmpty) return fromEnv;
    return null;
  }

  String? _legacyYamlFlutterVersion({Directory? cwd}) {
    final yaml = _readOhosYaml();
    final value = (yaml?['flutter_version'] ?? yaml?['flutterVersion'])
        ?.toString()
        .trim();
    if (value == null || value.isEmpty) return null;
    return value;
  }

  String? _legacyYamlEngineRevision({Directory? cwd}) {
    final yaml = _readOhosYaml();
    final value = (yaml?['engine_revision'] ?? yaml?['engineRev'])
        ?.toString()
        .trim();
    if (value == null || value.isEmpty) return null;
    return value;
  }

  Map<dynamic, dynamic>? _readOhosYaml() {
    try {
      // Legacy fallback only: when `ohos:` was a map with flutter_version /
      // engine_revision. Preferred form is a path string like android/ios.
      final root = shorebirdEnv.getShorebirdProjectRoot();
      if (root == null) return null;
      final file = shorebirdEnv.getShorebirdYamlFile(cwd: root);
      if (!file.existsSync()) return null;
      final doc = loadYaml(file.readAsStringSync());
      if (doc is YamlMap && doc['ohos'] is YamlMap) {
        return Map<dynamic, dynamic>.from(doc['ohos'] as YamlMap);
      }
      return null;
    } on Object {
      return null;
    }
  }
}

/// Global OHOS pin files under `~/.flutterpatch/bin/internal/`.
///
/// Thin wrapper so callers do not need to import ohos_flutter for pin I/O
/// alone; `OhosFlutter.use` remains the writer used by `flutter global --ohos`.
class OhosFlutterGlobalPins {
  /// Active global OHOS version label, if any.
  String? get currentVersion {
    // Deferred import avoided: read the same files OhosFlutter uses.
    final root = shorebirdEnv.shorebirdRoot.path;
    final file = File(
      p.join(root, 'bin', 'internal', 'ohos_flutter.version'),
    );
    if (!file.existsSync()) return null;
    final value = file.readAsStringSync().trim();
    return value.isEmpty ? null : value;
  }
}

/// Resolves Android/iOS Shorebird Flutter revision for the current project.
class ShorebirdFlutterPinResolver {
  /// Creates a resolver.
  ShorebirdFlutterPinResolver({FlutterpatchRcStore? store})
      : _store = store ?? FlutterpatchRcStore();

  final FlutterpatchRcStore _store;

  /// Project `.flutterpatchrc` flutter_revision, if pinned.
  String? projectFlutterRevision({Directory? cwd}) {
    final fromEnv =
        Platform.environment['FLUTTERPATCH_FLUTTER_REVISION']?.trim();
    if (fromEnv != null && fromEnv.isNotEmpty) return fromEnv;

    final rc = _store.load(cwd: cwd);
    final rev = rc.flutterRevision?.trim();
    if (rev != null && rev.isNotEmpty) return rev;
    return null;
  }

  /// Project flutter version label (for resolve when revision absent).
  String? projectFlutterVersion({Directory? cwd}) {
    final fromEnv =
        Platform.environment['FLUTTERPATCH_FLUTTER_VERSION']?.trim();
    if (fromEnv != null && fromEnv.isNotEmpty) return fromEnv;

    final version = _store.load(cwd: cwd).flutter?.trim();
    if (version != null && version.isNotEmpty) return version;
    return null;
  }
}
