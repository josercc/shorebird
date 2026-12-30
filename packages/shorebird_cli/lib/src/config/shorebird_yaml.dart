import 'package:json_annotation/json_annotation.dart';

part 'shorebird_yaml.g.dart';

/// The patch verification mode for the app.
@JsonEnum(fieldRename: FieldRename.snake)
enum PatchVerification {
  /// Verify the patch signature and hash before installing and loading.
  strict,

  /// Verify the patch signature and hash before installing, but not when
  /// loading from cache.
  installOnly,
}

/// {@template shorebird_yaml}
/// A Shorebird configuration file which contains metadata about the app.
/// {@endtemplate}
@JsonSerializable(anyMap: true, disallowUnrecognizedKeys: true)
class ShorebirdYaml {
  /// {@macro shorebird_yaml}
  const ShorebirdYaml({
    required this.appId,
    this.flavors,
    this.baseUrl,
    this.autoUpdate,
    this.patchVerification,
    this.uploadBaselines,
    this.uploadPatchResources,
    this.flutter,
    this.android,
    this.ios,
    this.ohos,
    this.preview,
  });

  /// Parses [ohos] as a path string (preferred) or a legacy map.
  ///
  /// Map form may use `project` / `path` / `dir` for the HarmonyOS project
  /// directory. Other map keys (e.g. `precheck_report`) are ignored here and
  /// still read from the raw YAML where needed.
  static String? ohosPathFromJson(Object? value) {
    if (value == null) return null;
    if (value is String) {
      final trimmed = value.trim();
      return trimmed.isEmpty ? null : trimmed;
    }
    if (value is Map) {
      for (final key in ['project', 'path', 'dir']) {
        final candidate = value[key]?.toString().trim();
        if (candidate != null && candidate.isNotEmpty) return candidate;
      }
      return null;
    }
    throw FormatException(
      'ohos must be a path string (like android/ios) or a map, got $value',
    );
  }

  /// Serializes [ohos] as a path string.
  static Object? ohosPathToJson(String? value) => value;

  /// Creates a [ShorebirdYaml] from a JSON map.
  factory ShorebirdYaml.fromJson(Map<dynamic, dynamic> json) =>
      _$ShorebirdYamlFromJson(json);

  /// Converts this [ShorebirdYaml] to a JSON map.
  Map<String, dynamic> toJson() => _$ShorebirdYamlToJson(this);

  /// The base app id.
  ///
  /// Example:
  /// `"8d3155a8-a048-4820-acca-824d26c29b71"`
  final String appId;

  /// A map of flavor names to app ids.
  ///
  /// Will be `null` for apps with no flavors.
  ///
  /// Example:
  /// ```json
  /// {
  ///   "development": "8d3155a8-a048-4820-acca-824d26c29b71",
  ///   "production": "d458e87a-7362-4386-9eeb-629db2af413a"
  /// }
  /// ```
  final Map<String, String>? flavors;

  /// The base url used to check for updates.
  final String? baseUrl;

  /// Whether or not to automatically update the app.
  ///
  /// When `false`, the app will not check for updates on launch. Updates can
  /// still be triggered manually via the Shorebird updater API.
  final bool? autoUpdate;

  /// The patch verification mode for the app.
  final PatchVerification? patchVerification;

  /// When `true`, `flutterpatch release` uploads OTA snapshot + resource
  /// baselines for the released platform after a successful publish.
  ///
  /// Equivalent to passing `--upload-baselines` on the CLI.
  final bool? uploadBaselines;

  /// When `true`, `flutterpatch patch` scans local Flutter assets, diffs
  /// against the server resource baseline for the target release version,
  /// and attaches `changed_resources` (uploading add/update files) when
  /// publishing the patch.
  ///
  /// Explicit `--assets` / `--baseline-assets` still take precedence.
  final bool? uploadPatchResources;

  /// Flutter project directory (contains `pubspec.yaml` / `lib`).
  ///
  /// Relative paths are resolved against the directory that contains
  /// `shorebird.yaml`. When omitted, defaults to the current working
  /// directory where `flutterpatch` is invoked.
  ///
  /// Used by `upload-snapshot`, `upload-resources`, `check-ota`, and
  /// release baseline uploads.
  final String? flutter;

  /// Android project directory for OTA snapshot scans and module preview.
  ///
  /// Relative paths are resolved against the directory that contains
  /// `shorebird.yaml`. When omitted, `<flutter>/android` is used if it
  /// exists for `upload-snapshot` / `check-ota`. For Flutter module
  /// `preview`, this path is also used as the native host when
  /// `preview.android.host_project` is omitted.
  final String? android;

  /// iOS project directory for OTA snapshot scans and module preview.
  ///
  /// Relative paths are resolved against the directory that contains
  /// `shorebird.yaml`. When omitted, `<flutter>/ios` is used if it
  /// exists for `upload-snapshot` / `check-ota`. For Flutter module
  /// `preview`, this path is also used as the native host when
  /// `preview.ios.host_project` is omitted.
  final String? ios;

  /// HarmonyOS host project directory (contains `AppScope` / `entry` / etc).
  ///
  /// Used by `flutterpatch release/patch -p ohos` (CLI wires this path to
  /// `<flutter>/ohos` for Flutter modules so `flutter build app` uses the
  /// real host) and by OTA snapshot scans (`upload-snapshot`, `check-ota`).
  /// Relative paths are resolved against the directory that contains
  /// `shorebird.yaml`. When omitted, `<flutter>/ohos` is used if it exists.
  ///
  /// Example (sibling of the Flutter app):
  /// ```yaml
  /// flutter: ./
  /// android: ../android
  /// ios: ../ios
  /// ohos: ../ohos
  /// ```
  ///
  /// Legacy map form is still accepted for migration (`project` / `path` /
  /// `dir`). Pins → `.flutterpatchrc`; bundleName → `**/app.json5`.
  /// Deprecated map keys (`workspace` / `build_script` / `out_app` /
  /// `out_zip` / `flutter_version`) are ignored for path resolution.
  @JsonKey(
    fromJson: ShorebirdYaml.ohosPathFromJson,
    toJson: ShorebirdYaml.ohosPathToJson,
  )
  final String? ohos;

  /// Optional overrides for Flutter module (`aar` / `ios-framework`) preview.
  ///
  /// When omitted, module preview falls back to top-level [android] / [ios]
  /// for the host project path and infers remaining settings (for example
  /// `application_id` from the host Gradle files). Use this block only when
  /// you need to override artifact locations, scheme, assemble task, etc.
  ///
  /// HarmonyOS module preview uses top-level [ohos] as the host project path
  /// (Flutter library from the release is merged into that host HAP).
  final PreviewConfig? preview;
}

/// {@template preview_config}
/// Host project settings used by module preview.
/// {@endtemplate}
@JsonSerializable(anyMap: true, disallowUnrecognizedKeys: true)
class PreviewConfig {
  /// {@macro preview_config}
  const PreviewConfig({this.android, this.ios});

  /// Creates a [PreviewConfig] from a JSON map.
  factory PreviewConfig.fromJson(Map<dynamic, dynamic> json) =>
      _$PreviewConfigFromJson(json);

  /// Converts this [PreviewConfig] to a JSON map.
  Map<String, dynamic> toJson() => _$PreviewConfigToJson(this);

  /// Android host settings for `aar` module preview.
  final PreviewAndroidConfig? android;

  /// iOS host settings for `ios-framework` module preview.
  final PreviewIosConfig? ios;
}

/// {@template preview_android_config}
/// Android host settings for module preview.
/// {@endtemplate}
@JsonSerializable(anyMap: true, disallowUnrecognizedKeys: true)
class PreviewAndroidConfig {
  /// {@macro preview_android_config}
  const PreviewAndroidConfig({
    required this.hostProject,
    required this.artifactDir,
    required this.applicationId,
    this.assembleTask = ':app:assembleRelease',
    this.buildNumber = '1.0',
  });

  /// Creates a [PreviewAndroidConfig] from a JSON map.
  factory PreviewAndroidConfig.fromJson(Map<dynamic, dynamic> json) =>
      _$PreviewAndroidConfigFromJson(json);

  /// Converts this [PreviewAndroidConfig] to a JSON map.
  Map<String, dynamic> toJson() => _$PreviewAndroidConfigToJson(this);

  /// Path to the native Android host project root (contains `gradlew`).
  ///
  /// Relative paths are resolved against the directory that contains
  /// `shorebird.yaml`.
  final String hostProject;

  /// Maven repository directory that receives the downloaded `aar`
  /// (typically the module's `release/` directory referenced by the host).
  ///
  /// Relative paths are resolved against the directory that contains
  /// `shorebird.yaml`.
  final String artifactDir;

  /// Application id of the host app (used for `adb` clear/start/logcat).
  final String applicationId;

  /// Gradle task used to build an installable host APK
  /// (default `:app:assembleRelease`).
  final String assembleTask;

  /// AAR Maven version / build number (matches `flutter build aar
  /// --build-number`, default `1.0`).
  final String buildNumber;
}

/// {@template preview_ios_config}
/// iOS host settings for module preview.
/// {@endtemplate}
@JsonSerializable(anyMap: true, disallowUnrecognizedKeys: true)
class PreviewIosConfig {
  /// {@macro preview_ios_config}
  const PreviewIosConfig({
    required this.hostProject,
    required this.frameworksDir,
    required this.scheme,
    this.configuration = 'Release',
    this.workspace,
    this.xcodeproj,
  });

  /// Creates a [PreviewIosConfig] from a JSON map.
  factory PreviewIosConfig.fromJson(Map<dynamic, dynamic> json) =>
      _$PreviewIosConfigFromJson(json);

  /// Converts this [PreviewIosConfig] to a JSON map.
  Map<String, dynamic> toJson() => _$PreviewIosConfigToJson(this);

  /// Path to the native iOS host project root.
  ///
  /// Relative paths are resolved against the directory that contains
  /// `shorebird.yaml`.
  final String hostProject;

  /// Directory that contains `App.xcframework` (replaced during preview).
  ///
  /// Relative paths are resolved against the directory that contains
  /// `shorebird.yaml`.
  final String frameworksDir;

  /// Xcode scheme used to build and install the host app.
  final String scheme;

  /// Xcode build configuration (default `Release`).
  final String configuration;

  /// Optional path to an `.xcworkspace` (relative to [hostProject] or
  /// absolute). When omitted, the first workspace under [hostProject] is
  /// used when present.
  final String? workspace;

  /// Optional path to an `.xcodeproj` (relative to [hostProject] or
  /// absolute). Used when [workspace] is not set / not found.
  final String? xcodeproj;
}

/// Extension on [ShorebirdYaml] to get the app id for a specific flavor.
extension AppIdExtension on ShorebirdYaml {
  /// Returns the app id for the given flavor.
  String getAppId({String? flavor}) {
    if (flavor == null || flavors == null) return appId;
    return flavors![flavor] ?? appId;
  }
}
