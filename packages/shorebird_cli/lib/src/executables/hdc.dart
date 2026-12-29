import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/shorebird_process.dart';

/// A reference to a [Hdc] instance.
final hdcRef = create(Hdc.new);

/// The [Hdc] instance available in the current zone.
Hdc get hdc => read(hdcRef);

/// A HarmonyOS / OpenHarmony device reported by `hdc list targets`.
class OhosDevice {
  /// Creates an [OhosDevice].
  const OhosDevice({
    required this.id,
    this.transport,
    this.state,
  });

  /// Connect key passed to `hdc -t`.
  final String id;

  /// Optional transport from `hdc list targets -v` (e.g. `USB`).
  final String? transport;

  /// Optional connection state (e.g. `Connected`).
  final String? state;

  /// Human-readable label for prompts.
  String get displayName {
    final bits = <String>[
      if (transport != null && transport!.isNotEmpty) transport!,
      if (state != null && state!.isNotEmpty) state!,
    ];
    if (bits.isEmpty) return id;
    return '$id (${bits.join(', ')})';
  }

  @override
  String toString() => displayName;
}

/// Metadata read from a HarmonyOS `.app` package (`pack.info`).
class OhosAppPackageInfo {
  /// Creates [OhosAppPackageInfo].
  const OhosAppPackageInfo({
    required this.bundleName,
    required this.mainAbility,
  });

  /// Application bundle name (`com.example.app`).
  final String bundleName;

  /// Main ability name used with `aa start -a` (e.g. `EntryAbility`).
  final String mainAbility;
}

/// A wrapper around the OpenHarmony / HarmonyOS `hdc` command.
class Hdc {
  /// Resolves the `hdc` binary path.
  ///
  /// Order: `HDC_HOME` / `HDC_PATH` → `PATH` → common SDK env vars and
  /// macOS default OpenHarmony / DevEco locations.
  String? resolveHdcPath() {
    final env = Platform.environment;
    for (final key in ['HDC_PATH', 'HDC_HOME']) {
      final raw = env[key]?.trim();
      if (raw == null || raw.isEmpty) continue;
      final direct = File(raw);
      if (direct.existsSync() &&
          direct.statSync().type == FileSystemEntityType.file) {
        return direct.path;
      }
      final nested = File(
        p.join(raw, Platform.isWindows ? 'hdc.exe' : 'hdc'),
      );
      if (nested.existsSync()) return nested.path;
    }

    final which = _whichHdc();
    if (which != null) return which;

    final sdkRoots = <String>[
      for (final key in [
        'OHOS_HOME',
        'OHOS_SDK_HOME',
        'HOS_SDK_HOME',
        'DEVECO_SDK_HOME',
      ])
        if ((env[key] ?? '').trim().isNotEmpty) env[key]!.trim(),
      if ((env['HOME'] ?? '').isNotEmpty) ...[
        p.join(env['HOME']!, 'Library', 'OpenHarmony', 'Sdk'),
        p.join(env['HOME']!, 'Library', 'Huawei', 'Sdk'),
        p.join(
          env['HOME']!,
          'Library',
          'Huawei',
          'Sdk',
          'HarmonyOS',
        ),
      ],
      '/Applications/DevEco-Studio.app/Contents/sdk',
      '/Applications/DevEco-Studio.app/Contents/sdk/default',
    ];

    for (final root in sdkRoots) {
      final found = _findHdcUnderSdk(root);
      if (found != null) return found;
    }
    return null;
  }

  String? _whichHdc() {
    try {
      final result = Process.runSync(
        Platform.isWindows ? 'where' : 'which',
        [
          if (Platform.isWindows) 'hdc.exe' else 'hdc',
        ],
      );
      if (result.exitCode != 0) return null;
      final line = '${result.stdout}'.trim().split('\n').first.trim();
      if (line.isEmpty) return null;
      return File(line).existsSync() ? line : null;
    } on Object {
      return null;
    }
  }

  String? _findHdcUnderSdk(String sdkRoot) {
    final root = Directory(sdkRoot);
    if (!root.existsSync()) return null;
    final hdcName = Platform.isWindows ? 'hdc.exe' : 'hdc';
    final preferred = <String>[
      p.join(sdkRoot, 'toolchains', hdcName),
      p.join(sdkRoot, 'openharmony', 'toolchains', hdcName),
      p.join(sdkRoot, 'base', 'toolchains', hdcName),
    ];
    for (final path in preferred) {
      if (File(path).existsSync()) return path;
    }

    // Scan one level for `*/toolchains/hdc` (API folders like `23/`).
    try {
      for (final entity in root.listSync(followLinks: false)) {
        if (entity is! Directory) continue;
        for (final candidate in [
          p.join(entity.path, 'toolchains', hdcName),
          p.join(entity.path, 'openharmony', 'toolchains', hdcName),
          p.join(entity.path, 'base', 'toolchains', hdcName),
        ]) {
          if (File(candidate).existsSync()) return candidate;
        }
      }
    } on Object {
      // ignore unreadable SDK trees
    }
    return null;
  }

  Future<ShorebirdProcessResult> _exec(List<String> args) async {
    final hdcPath = resolveHdcPath();
    if (hdcPath == null) {
      throw Exception(
        'Unable to locate hdc. Install DevEco / OpenHarmony SDK toolchains '
        'or set HDC_PATH.',
      );
    }
    return process.run(hdcPath, args);
  }

  /// Combined stdout+stderr from an hdc invocation.
  static String combinedOutput(ShorebirdProcessResult result) =>
      '${result.stdout}\n${result.stderr}'.trim();

  /// Whether hdc reported failure in process output.
  ///
  /// HarmonyOS `hdc` often exits 0 even when install/start/uninstall fail,
  /// putting `error: …` / `failed to …` only in stdout (e.g. signature verify).
  static bool outputIndicatesFailure(String output) {
    final lower = output.toLowerCase();
    if (lower.contains('successfully')) {
      // e.g. "install bundle successfully" / "uninstall bundle successfully"
      return false;
    }
    return lower.contains('error:') ||
        lower.contains('failed to ') ||
        lower.contains('failure') ||
        RegExp(r'\berror\b.*\bcode:\s*\d+').hasMatch(lower);
  }

  void _ensureSuccess({
    required ShorebirdProcessResult result,
    required String action,
  }) {
    final output = combinedOutput(result);
    if (result.exitCode != 0 || outputIndicatesFailure(output)) {
      final detail = output.isEmpty ? '(no hdc output)' : output;
      throw Exception('Unable to $action: $detail');
    }
  }

  Future<Process> _stream(List<String> args) async {
    final hdcPath = resolveHdcPath();
    if (hdcPath == null) {
      throw Exception(
        'Unable to locate hdc. Install DevEco / OpenHarmony SDK toolchains '
        'or set HDC_PATH.',
      );
    }
    return process.start(hdcPath, args);
  }

  List<String> _deviceArgs(String? deviceId) =>
      deviceId == null ? const [] : ['-t', deviceId];

  /// Lists connected HarmonyOS devices from `hdc list targets -v`.
  Future<List<OhosDevice>> listDevices() async {
    final result = await _exec(['list', 'targets', '-v']);
    if (result.exitCode != 0) {
      throw Exception('Unable to list devices: ${result.stderr}');
    }

    final devices = <OhosDevice>[];
    for (final line in '${result.stdout}'.split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      // Empty / no device markers from older hdc builds.
      if (trimmed == '[Empty]' || trimmed.toLowerCase() == 'empty') {
        continue;
      }

      // Verbose: `<id>\tUSB\tConnected\tlocalhost`
      // Plain:   `<id>`
      final parts = trimmed.split(RegExp(r'\s+'));
      if (parts.isEmpty) continue;
      final id = parts.first;
      if (id.isEmpty) continue;
      devices.add(
        OhosDevice(
          id: id,
          transport: parts.length > 1 ? parts[1] : null,
          state: parts.length > 2 ? parts[2] : null,
        ),
      );
    }
    return devices;
  }

  /// Installs a `.app` / `.hap` / `.hsp` package (`hdc install -r`).
  Future<void> installApp({
    required String packagePath,
    String? deviceId,
  }) async {
    final result = await _exec([
      ..._deviceArgs(deviceId),
      'install',
      '-r',
      packagePath,
    ]);
    _ensureSuccess(result: result, action: 'install package');
  }

  /// Uninstalls [bundleName] (`hdc uninstall`). Ignores "not installed".
  Future<void> uninstallApp({
    required String bundleName,
    String? deviceId,
  }) async {
    final result = await _exec([
      ..._deviceArgs(deviceId),
      'uninstall',
      bundleName,
    ]);
    if (result.exitCode == 0 &&
        !outputIndicatesFailure(combinedOutput(result))) {
      return;
    }
    final combined = combinedOutput(result).toLowerCase();
    if (combined.contains('not installed') ||
        combined.contains('not exist') ||
        combined.contains('missing installed bundle') ||
        combined.contains('error: failed to get information')) {
      return;
    }
    throw Exception(
      'Unable to uninstall $bundleName: ${combinedOutput(result)}',
    );
  }

  /// Force-stops [bundleName].
  Future<void> forceStop({
    required String bundleName,
    String? deviceId,
  }) async {
    final result = await _exec([
      ..._deviceArgs(deviceId),
      'shell',
      'aa',
      'force-stop',
      bundleName,
    ]);
    final output = combinedOutput(result);
    // Treat "not installed" as success so preview can proceed to start after
    // a fresh install path; real install failures are caught earlier.
    final lower = output.toLowerCase();
    if (lower.contains('not installed') ||
        lower.contains('corresponding to the specified package name')) {
      return;
    }
    _ensureSuccess(result: result, action: 'force-stop $bundleName');
  }

  /// Starts the ability with `aa start -a/-b`.
  Future<void> startApp({
    required String bundleName,
    required String ability,
    String? deviceId,
  }) async {
    final result = await _exec([
      ..._deviceArgs(deviceId),
      'shell',
      'aa',
      'start',
      '-a',
      ability,
      '-b',
      bundleName,
    ]);
    _ensureSuccess(result: result, action: 'start app');
  }

  /// Streams device hilog (`hdc hilog`).
  Future<Process> hilog({String? deviceId}) {
    return _stream([
      ..._deviceArgs(deviceId),
      'hilog',
    ]);
  }

  /// Reads `bundleName` + main ability from `pack.info` inside a `.app` zip.
  static OhosAppPackageInfo readPackageInfo(File appFile) {
    if (!appFile.existsSync()) {
      throw Exception('HarmonyOS .app not found: ${appFile.path}');
    }

    final archive = ZipDecoder().decodeBytes(appFile.readAsBytesSync());
    final packEntry = archive.findFile('pack.info');
    if (packEntry == null) {
      throw Exception('pack.info missing in ${appFile.path}');
    }
    final packJson =
        jsonDecode(utf8.decode(packEntry.content as List<int>))
            as Map<String, dynamic>;
    final summary = packJson['summary'] as Map<String, dynamic>?;
    final app = summary?['app'] as Map<String, dynamic>?;
    final bundleName = app?['bundleName'] as String?;
    if (bundleName == null || bundleName.isEmpty) {
      throw Exception('bundleName missing in pack.info (${appFile.path})');
    }

    String? mainAbility;
    final modules = summary?['modules'];
    if (modules is List && modules.isNotEmpty) {
      final first = modules.first;
      if (first is Map) {
        mainAbility = first['mainAbility'] as String?;
        if (mainAbility == null || mainAbility.isEmpty) {
          final abilities = first['abilities'];
          if (abilities is List && abilities.isNotEmpty) {
            final ability = abilities.first;
            if (ability is Map) {
              mainAbility = ability['name'] as String?;
            }
          }
        }
      }
    }
    mainAbility ??= 'EntryAbility';

    return OhosAppPackageInfo(
      bundleName: bundleName,
      mainAbility: mainAbility,
    );
  }
}
