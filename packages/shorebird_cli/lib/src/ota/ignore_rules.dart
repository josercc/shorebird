// flutterpatch: ownership=OURS — from meta_ota
import 'dart:io';

import 'package:path/path.dart' as p;

/// Ignore file name under the Flutter project root (or a parent dir).
///
/// Matching paths are **excluded from comparison / inventory** (noise).
const String flutterPatchIgnoreFileName = '.flutterpatchignore';

/// Legacy meta_ota ignore file (still loaded for compatibility).
const String metaOtaIgnoreFileName = '.meta_otaignore';

/// Paths that **cannot be hot-updated** if they change (e.g. a specific asset).
///
/// Same gitignore syntax as [flutterPatchIgnoreFileName], but opposite
/// resource semantics: still inventoried and compared; a change aborts patch
/// and requires a full release. Not packaged into the app.
///
/// Prefer [flutterPatchSupportedResourcesFileName] for extension-level policy:
/// unsupported suffixes are auto-ignored instead of listed here one-by-one.
const String flutterPatchUnsupportedResourcesFileName =
    '.flutterpatch-unsupported-resources';

/// Whitelist of resource extensions that may be hot-updated (images / video /
/// audio by default).
///
/// One extension per line (`png` or `.png`). Assets whose extension is not
/// listed are **auto-ignored** during scan and diff (not compared, not
/// uploaded).
const String flutterPatchSupportedResourcesFileName =
    '.flutterpatch-supported-resources';

/// Built-in hot-updatable extensions when no supported-resources file exists.
const Set<String> defaultSupportedResourceExtensions = {
  // Images
  'png',
  'jpg',
  'jpeg',
  'gif',
  'webp',
  'bmp',
  'svg',
  'ico',
  'heic',
  'heif',
  // Video
  'mp4',
  'mov',
  'webm',
  'avi',
  'mkv',
  'm4v',
  // Audio
  'mp3',
  'wav',
  'aac',
  'm4a',
  'ogg',
  'flac',
  'opus',
};

/// Default contents written for [flutterPatchSupportedResourcesFileName].
const String defaultSupportedResourcesFileContents = '''
# Extensions that can be hot-updated as Flutter assets (one per line).
# `.png` and `png` are equivalent. Blank lines and # comments are ignored.
# Assets whose extension is not listed are auto-ignored during scan/diff.

# Images
png
jpg
jpeg
gif
webp
bmp
svg
ico
heic
heif

# Video
mp4
mov
webm
avi
mkv
m4v

# Audio
mp3
wav
aac
m4a
ogg
flac
opus
''';

/// Supported platform section headers in ignore files:
/// `[android]` / `[ios]` / `[ohos]`.
const Set<String> ignorePlatformSections = {'android', 'ios', 'ohos'};

/// Project-level path rules (gitignore subset) for OTA / resource flows.
///
/// Syntax:
/// - blank lines and `#` comments are ignored
/// - `*` matches within one path segment; `**` matches across segments
/// - trailing `/` matches a directory prefix only
/// - leading `/` anchors to the path root
/// - a name without `/` matches that file or directory anywhere
/// - `!pattern` negates a previous ignore (re-includes)
/// - `[android]` / `[ios]` / `[ohos]` section headers: rules below apply only
///   when that platform is being checked (unscoped rules always apply)
///
/// Load with [FlutterPatchIgnore.load] (exclude from compare) or
/// [FlutterPatchIgnore.loadUnsupported] (block hot-update when changed).
class FlutterPatchIgnore {
  FlutterPatchIgnore._({
    required this.projectDir,
    required this.filePath,
    required this.platform,
    required List<_IgnoreRule> rules,
  }) : _rules = rules;

  /// Directory used as the search start (usually Flutter app dir).
  final String projectDir;

  /// Absolute path of the loaded rules file, or null if none existed.
  final String? filePath;

  /// Platform filter used when loading (`android` / `ios` / `ohos`), or null
  /// for all.
  final String? platform;

  final List<_IgnoreRule> _rules;

  bool get isEmpty => _rules.isEmpty;

  int get ruleCount => _rules.length;

  /// Load `.flutterpatchignore` or legacy `.meta_otaignore`, walking up parents.
  ///
  /// Matching paths are skipped in snapshot/asset inventory and diffs.
  ///
  /// When [platform] is `android`, `ios`, or `ohos`, only unscoped rules and
  /// that platform's section are kept. When null, all sections are included.
  factory FlutterPatchIgnore.load(String projectDir, {String? platform}) {
    return FlutterPatchIgnore._loadFirst(
      projectDir,
      fileNames: const [flutterPatchIgnoreFileName, metaOtaIgnoreFileName],
      platform: platform,
    );
  }

  /// Load `.flutterpatch-unsupported-resources` (cannot hot-update if changed).
  factory FlutterPatchIgnore.loadUnsupported(
    String projectDir, {
    String? platform,
  }) {
    return FlutterPatchIgnore._loadFirst(
      projectDir,
      fileNames: const [flutterPatchUnsupportedResourcesFileName],
      platform: platform,
    );
  }

  factory FlutterPatchIgnore._loadFirst(
    String projectDir, {
    required List<String> fileNames,
    String? platform,
  }) {
    final start = p.normalize(p.absolute(projectDir));
    final found = _findNamedFile(start, fileNames);
    if (found == null) {
      return FlutterPatchIgnore._(
        projectDir: start,
        filePath: null,
        platform: platform,
        rules: const [],
      );
    }
    return FlutterPatchIgnore.parse(
      File(found).readAsStringSync(),
      projectDir: start,
      filePath: found,
      platform: platform,
    );
  }

  static String? _findNamedFile(String startDir, List<String> fileNames) {
    var dir = Directory(startDir);
    for (var i = 0; i < 20; i++) {
      for (final name in fileNames) {
        final candidate = File(p.join(dir.path, name));
        if (candidate.existsSync()) {
          return p.normalize(candidate.absolute.path);
        }
      }
      final parent = dir.parent;
      if (parent.path == dir.path) break;
      dir = parent;
    }
    return null;
  }

  /// Parse ignore / unsupported file contents.
  factory FlutterPatchIgnore.parse(
    String contents, {
    String projectDir = '',
    String? filePath,
    String? platform,
  }) {
    final normalizedPlatform = _normalizePlatform(platform);
    final rules = <_IgnoreRule>[];
    String? currentSection;

    for (final rawLine in contents.split(RegExp(r'\r?\n'))) {
      var line = rawLine.trimRight();
      if (line.isEmpty) continue;
      if (line.trimLeft().startsWith('#')) continue;

      final section = _parseSectionHeader(line.trim());
      if (section != null) {
        currentSection = section;
        continue;
      }

      // Skip rules from a platform section that does not match [platform].
      if (currentSection != null &&
          normalizedPlatform != null &&
          currentSection != normalizedPlatform) {
        continue;
      }

      var negate = false;
      if (line.startsWith('!')) {
        negate = true;
        line = line.substring(1);
      }
      line = line.trim();
      if (line.isEmpty) continue;

      rules.add(
        _IgnoreRule(
          pattern: line.replaceAll('\\', '/'),
          negate: negate,
        ),
      );
    }
    return FlutterPatchIgnore._(
      projectDir: projectDir,
      filePath: filePath,
      platform: normalizedPlatform,
      rules: rules,
    );
  }

  factory FlutterPatchIgnore.empty({
    String projectDir = '',
    String? platform,
  }) => FlutterPatchIgnore._(
    projectDir: projectDir,
    filePath: null,
    platform: _normalizePlatform(platform),
    rules: const [],
  );

  static String? _normalizePlatform(String? platform) {
    if (platform == null || platform.isEmpty) return null;
    final p = platform.trim().toLowerCase();
    if (!ignorePlatformSections.contains(p)) {
      throw ArgumentError.value(
        platform,
        'platform',
        'must be one of: ${ignorePlatformSections.join(", ")}',
      );
    }
    return p;
  }

  /// `[android]` / `[ios]` / `[ohos]` (case-insensitive). Returns null if not
  /// a header.
  static String? _parseSectionHeader(String line) {
    if (!line.startsWith('[') || !line.endsWith(']')) return null;
    final name = line.substring(1, line.length - 1).trim().toLowerCase();
    if (ignorePlatformSections.contains(name)) return name;
    return null;
  }

  /// Whether [path] (posix, as stored in snapshot/resources) matches a rule.
  bool isIgnored(String path) {
    if (_rules.isEmpty) return false;
    final normalized = path.replaceAll('\\', '/');
    if (normalized.isEmpty) return false;

    var ignored = false;
    for (final rule in _rules) {
      if (rule.matches(normalized)) {
        ignored = !rule.negate;
      }
    }
    return ignored;
  }

  /// Whether a snapshot path should be skipped under local ignore rules.
  ///
  /// Checks the full stored path (e.g. `package:foo/lib/x.dart`) and, for
  /// dependency entries, the package-relative path (`lib/x.dart`) as well.
  bool isIgnoredSnapshotPath(String path) {
    final normalized = path.replaceAll('\\', '/');
    if (isIgnored(normalized)) return true;
    if (normalized.startsWith('package:')) {
      final slash = normalized.indexOf('/', 'package:'.length);
      if (slash != -1 && isIgnored(normalized.substring(slash + 1))) {
        return true;
      }
    }
    return false;
  }

  /// Whether a scanned asset (`package` + relative [path]) matches these rules.
  bool isIgnoredAsset({required String package, required String path}) {
    final rel = path.replaceAll('\\', '/');
    if (isIgnored(rel)) return true;
    if (package.isNotEmpty && isIgnored('package:$package/$rel')) {
      return true;
    }
    return false;
  }
}

/// Whitelist of file extensions allowed in Flutter asset hot-update flows.
///
/// Load with [SupportedResourceExtensions.load] (file or built-in defaults).
/// Assets whose extension is not listed are treated as ignored.
class SupportedResourceExtensions {
  SupportedResourceExtensions._({
    required this.projectDir,
    required this.filePath,
    required Set<String> extensions,
  }) : _extensions = extensions;

  /// Directory used as the search start (usually Flutter app dir).
  final String projectDir;

  /// Absolute path of the loaded file, or null when using built-in defaults.
  final String? filePath;

  final Set<String> _extensions;

  /// Normalized extensions without a leading `.` (lowercase).
  Set<String> get extensions => Set.unmodifiable(_extensions);

  /// Whether the whitelist contains no extensions.
  bool get isEmpty => _extensions.isEmpty;

  /// Number of whitelisted extensions.
  int get extensionCount => _extensions.length;

  /// Built-in image / video / audio extensions.
  factory SupportedResourceExtensions.defaults({String projectDir = ''}) =>
      SupportedResourceExtensions._(
        projectDir: projectDir,
        filePath: null,
        extensions: Set<String>.from(defaultSupportedResourceExtensions),
      );

  /// Load `.flutterpatch-supported-resources`, walking up parents.
  ///
  /// When no file exists, returns [SupportedResourceExtensions.defaults].
  /// When [ensureFile] is true and no file is found, writes the default
  /// template at [projectDir] and loads it.
  factory SupportedResourceExtensions.load(
    String projectDir, {
    bool ensureFile = false,
  }) {
    final start = p.normalize(p.absolute(projectDir));
    final found = FlutterPatchIgnore._findNamedFile(start, const [
      flutterPatchSupportedResourcesFileName,
    ]);
    if (found != null) {
      return SupportedResourceExtensions.parse(
        File(found).readAsStringSync(),
        projectDir: start,
        filePath: found,
      );
    }
    if (ensureFile) {
      final created = ensureSupportedResourcesFile(start);
      return SupportedResourceExtensions.parse(
        File(created).readAsStringSync(),
        projectDir: start,
        filePath: created,
      );
    }
    return SupportedResourceExtensions.defaults(projectDir: start);
  }

  /// Parse supported-resources file contents.
  ///
  /// Empty or comment-only files fall back to
  /// [defaultSupportedResourceExtensions].
  factory SupportedResourceExtensions.parse(
    String contents, {
    String projectDir = '',
    String? filePath,
  }) {
    final extensions = <String>{};
    for (final rawLine in contents.split(RegExp(r'\r?\n'))) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#')) continue;
      final normalized = _normalizeExtension(line);
      if (normalized != null) extensions.add(normalized);
    }
    if (extensions.isEmpty) {
      extensions.addAll(defaultSupportedResourceExtensions);
    }
    return SupportedResourceExtensions._(
      projectDir: projectDir,
      filePath: filePath,
      extensions: extensions,
    );
  }

  /// Whether [path] has an extension on the whitelist.
  bool isSupportedPath(String path) {
    final ext = extensionOfPath(path);
    if (ext == null) return false;
    return _extensions.contains(ext);
  }

  /// File extension without `.`, lowercase; null if [path] has none.
  static String? extensionOfPath(String path) {
    final normalized = path.replaceAll('\\', '/');
    final base = normalized.contains('/')
        ? normalized.substring(normalized.lastIndexOf('/') + 1)
        : normalized;
    final dot = base.lastIndexOf('.');
    if (dot <= 0 || dot == base.length - 1) return null;
    return base.substring(dot + 1).toLowerCase();
  }

  static String? _normalizeExtension(String raw) {
    var value = raw.trim().toLowerCase();
    if (value.isEmpty) return null;
    if (value.startsWith('*.')) value = value.substring(2);
    if (value.startsWith('.')) value = value.substring(1);
    if (value.isEmpty || value.contains('/') || value.contains('*')) {
      return null;
    }
    return value;
  }
}

/// Write [defaultSupportedResourcesFileContents] under [projectDir] if missing.
///
/// Returns the absolute path of the file (existing or newly created).
String ensureSupportedResourcesFile(String projectDir) {
  final path = p.join(
    p.normalize(p.absolute(projectDir)),
    flutterPatchSupportedResourcesFileName,
  );
  final file = File(path);
  if (!file.existsSync()) {
    file.writeAsStringSync(defaultSupportedResourcesFileContents);
  }
  return path;
}

class _IgnoreRule {
  _IgnoreRule({required this.pattern, required this.negate})
    : _regex = _compile(pattern);

  final String pattern;
  final bool negate;
  final RegExp _regex;

  bool matches(String path) => _regex.hasMatch(path);

  static RegExp _compile(String rawPattern) {
    var pattern = rawPattern;
    if (pattern.startsWith('/')) pattern = pattern.substring(1);
    final dirOnly = pattern.endsWith('/');
    if (dirOnly) pattern = pattern.substring(0, pattern.length - 1);

    final anchored = rawPattern.startsWith('/');
    final hasSlash = pattern.contains('/');
    final basenameRule = !anchored && !hasSlash;

    final buf = StringBuffer();
    if (anchored || hasSlash) {
      buf.write('^');
    } else {
      buf.write('(^|/)');
    }

    buf.write(_globToRegex(pattern));

    if (dirOnly || basenameRule) {
      buf.write(r'(?:/.*)?$');
    } else {
      buf.write(r'$');
    }

    return RegExp(buf.toString());
  }

  static String _globToRegex(String glob) {
    final buf = StringBuffer();
    for (var i = 0; i < glob.length; i++) {
      final c = glob[i];
      if (c == '*' && i + 1 < glob.length && glob[i + 1] == '*') {
        i++;
        if (i + 1 < glob.length && glob[i + 1] == '/') {
          i++;
          buf.write('(?:.*/)?');
        } else {
          buf.write('.*');
        }
        continue;
      }
      switch (c) {
        case '*':
          buf.write('[^/]*');
        case '?':
          buf.write('[^/]');
        case '.':
        case '+':
        case '(':
        case ')':
        case '[':
        case ']':
        case '{':
        case '}':
        case '|':
        case '^':
        case r'$':
        case '\\':
          buf.write('\\$c');
        default:
          buf.write(c);
      }
    }
    return buf.toString();
  }
}
