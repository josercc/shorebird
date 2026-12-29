import 'dart:io';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/executables/java.dart';
import 'package:shorebird_cli/src/platform.dart';
import 'package:shorebird_cli/src/shorebird_process.dart';

/// A reference to an [OhosDeviceSigner] instance.
final ohosDeviceSignerRef = create(OhosDeviceSigner.new);

/// The [OhosDeviceSigner] instance available in the current zone.
OhosDeviceSigner get ohosDeviceSigner => read(ohosDeviceSignerRef);

/// Re-signs HarmonyOS packages with a device (UDID-whitelisted) Profile so
/// `hdc install` works on connected hardware.
///
/// Release artifacts are often signed for AppGallery / another profile and fail
/// local install with `verify app signature failed`. Preview therefore:
/// 1. Extracts `*.hap` from a downloaded `.app` (or accepts a `.hap` directly)
/// 2. Re-signs each HAP with device Profile materials / `sign_device_hap.sh`
///
/// Materials match `scripts/profile_sign_install.sh`:
/// - Prefer `HMS_DEVICE_SIGN_SCRIPT` or
///   `$FLUTTERPATCH_OHOS_WORKSPACE/scripts/sign_device_hap.sh`
/// - Else invoke `hap-sign-tool.jar` with `HMS_*` env defaults
class OhosDeviceSigner {
  /// Re-signs [input] (`.app` or `.hap`) for local device install.
  ///
  /// Returns one or more device-signed `.hap` files to pass to `hdc install`.
  Future<List<File>> resignForDeviceInstall(File input) async {
    if (!input.existsSync()) {
      throw Exception('Package not found: ${input.path}');
    }

    final workDir = await Directory.systemTemp.createTemp(
      'flutterpatch_ohos_resign_',
    );
    try {
      final haps = await _collectHaps(input: input, workDir: workDir);
      if (haps.isEmpty) {
        throw Exception('No .hap found inside ${input.path}');
      }

      final signed = <File>[];
      for (final hap in haps) {
        final out = File(
          p.join(
            input.parent.path,
            '${p.basenameWithoutExtension(hap.path)}-device-signed.hap',
          ),
        );
        await _resignPackage(input: hap, output: out);
        signed.add(out);
      }
      return signed;
    } finally {
      try {
        workDir.deleteSync(recursive: true);
      } on Object {
        // ignore cleanup failures
      }
    }
  }

  Future<List<File>> _collectHaps({
    required File input,
    required Directory workDir,
  }) async {
    final ext = p.extension(input.path).toLowerCase();
    if (ext == '.hap' || ext == '.hsp') {
      return [input];
    }

    // `.app` is a zip of pack.info + one or more HAPs.
    final archive = ZipDecoder().decodeBytes(input.readAsBytesSync());
    final haps = <File>[];
    for (final entry in archive.files) {
      if (!entry.isFile) continue;
      final name = entry.name;
      if (!name.toLowerCase().endsWith('.hap') &&
          !name.toLowerCase().endsWith('.hsp')) {
        continue;
      }
      final out = File(p.join(workDir.path, p.basename(name)));
      out.writeAsBytesSync(entry.content as List<int>);
      haps.add(out);
    }
    return haps;
  }

  Future<void> _resignPackage({
    required File input,
    required File output,
  }) async {
    final script = resolveSignScript();
    if (script != null) {
      await _resignWithScript(script: script, input: input, output: output);
      return;
    }
    await _resignWithHapSignTool(input: input, output: output);
  }

  /// Resolves an external sign script, if configured / discoverable.
  String? resolveSignScript() {
    final env = platform.environment;
    for (final key in [
      'HMS_DEVICE_SIGN_SCRIPT',
      'FLUTTERPATCH_DEVICE_SIGN_SCRIPT',
    ]) {
      final raw = env[key]?.trim();
      if (raw != null && raw.isNotEmpty && File(raw).existsSync()) {
        return raw;
      }
    }
    final workspace = env['FLUTTERPATCH_OHOS_WORKSPACE']?.trim();
    if (workspace != null && workspace.isNotEmpty) {
      final candidate = p.join(workspace, 'scripts', 'sign_device_hap.sh');
      if (File(candidate).existsSync()) return candidate;
    }
    const fallback =
        '/Volumes/KingSSD/flutter_patch_ohos/scripts/sign_device_hap.sh';
    if (File(fallback).existsSync()) return fallback;
    return null;
  }

  Future<void> _resignWithScript({
    required String script,
    required File input,
    required File output,
  }) async {
    final workDir = await Directory.systemTemp.createTemp(
      'flutterpatch_ohos_sign_script_',
    );
    try {
      final result = await process.run(
        'bash',
        [script, input.path, output.path],
        environment: {
          ...platform.environment,
          'HMS_SIGN_WORKDIR': workDir.path,
        },
      );
      final combined = '${result.stdout}\n${result.stderr}'.trim();
      if (result.exitCode != 0 || !output.existsSync()) {
        throw Exception(
          'Device Profile re-sign failed via $script '
          '(exit ${result.exitCode}):\n$combined',
        );
      }
    } finally {
      try {
        workDir.deleteSync(recursive: true);
      } on Object {
        // ignore cleanup failures
      }
    }
  }

  Future<void> _resignWithHapSignTool({
    required File input,
    required File output,
  }) async {
    final materials = _resolveMaterials();
    final javaExe = java.executable;
    if (javaExe == null) {
      throw Exception(
        'Unable to locate java for hap-sign-tool. Set JAVA_HOME or install '
        'Android Studio / a JDK.',
      );
    }

    final result = await process.run(
      javaExe,
      [
        '-jar',
        materials.hapSignToolJar,
        'sign-app',
        '-mode',
        'localSign',
        '-keyAlias',
        materials.keyAlias,
        '-appCertFile',
        materials.certChain,
        '-profileFile',
        materials.profile,
        '-inFile',
        input.path,
        '-signAlg',
        'SHA256withECDSA',
        '-compatibleVersion',
        materials.compatibleVersion,
        '-keystoreFile',
        materials.keystore,
        '-keystorePwd',
        materials.keystorePassword,
        '-keyPwd',
        materials.keyPassword,
        '-signCode',
        '1',
        '-outFile',
        output.path,
      ],
    );
    final combined = '${result.stdout}\n${result.stderr}'.trim();
    final ok = result.exitCode == 0 &&
        combined.toLowerCase().contains('sign-app success') &&
        output.existsSync();
    if (!ok) {
      throw Exception(
        'Device Profile re-sign failed via hap-sign-tool '
        '(exit ${result.exitCode}):\n$combined\n\n'
        'Set HMS_DEVICE_PROFILE / HMS_RELEASE_KEYSTORE / HMS_APP_CERT_CHAIN '
        'or HMS_DEVICE_SIGN_SCRIPT / FLUTTERPATCH_OHOS_WORKSPACE.',
      );
    }
  }

  _SignMaterials _resolveMaterials() {
    final env = platform.environment;
    String? pick(String key, [String? fallback]) {
      final v = env[key]?.trim();
      if (v != null && v.isNotEmpty) return v;
      return fallback;
    }

    final certDir = pick(
      'HMS_RELEASE_CERT_DIR',
      p.join(
        platform.environment['HOME'] ?? '',
        'Documents',
        'meta_app_2.0_ohos',
        '鸿蒙发布证书',
      ),
    )!;

    final profile = pick(
      'HMS_DEVICE_PROFILE',
      p.join(certDir, '指定设备发布.p7b'),
    )!;
    final keystore = pick(
      'HMS_RELEASE_KEYSTORE',
      p.join(certDir, 'HMSRelease.p12'),
    )!;
    final chain = pick(
      'HMS_APP_CERT_CHAIN',
      '/Volumes/FlutterHOS/temp/app_release_resign/appCertChain.cer',
    )!;
    final libs = pick(
      'HAP_SIGN_LIBS',
      '/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/toolchains/lib',
    )!;
    final jar = p.join(libs, 'hap-sign-tool.jar');

    final missing = <String>[];
    if (!File(profile).existsSync()) {
      missing.add('HMS_DEVICE_PROFILE=$profile');
    }
    if (!File(keystore).existsSync()) {
      missing.add('HMS_RELEASE_KEYSTORE=$keystore');
    }
    if (!File(chain).existsSync()) {
      missing.add('HMS_APP_CERT_CHAIN=$chain');
    }
    if (!File(jar).existsSync()) {
      missing.add('hap-sign-tool.jar under HAP_SIGN_LIBS=$libs');
    }
    if (missing.isNotEmpty) {
      throw Exception(
        'Missing HarmonyOS device-sign materials for preview re-sign:\n'
        '  - ${missing.join('\n  - ')}\n'
        'Or point HMS_DEVICE_SIGN_SCRIPT / FLUTTERPATCH_OHOS_WORKSPACE at '
        'sign_device_hap.sh.',
      );
    }

    return _SignMaterials(
      hapSignToolJar: jar,
      profile: profile,
      keystore: keystore,
      certChain: chain,
      keyAlias: pick('HMS_RELEASE_KEY_ALIAS', 'HMSRelease')!,
      keystorePassword: pick('HMS_RELEASE_KEYSTORE_PWD', 'winner@2020')!,
      keyPassword: pick('HMS_RELEASE_KEY_PWD', 'winner@2020')!,
      compatibleVersion: pick('HMS_COMPATIBLE_VERSION', '23')!,
    );
  }
}

class _SignMaterials {
  const _SignMaterials({
    required this.hapSignToolJar,
    required this.profile,
    required this.keystore,
    required this.certChain,
    required this.keyAlias,
    required this.keystorePassword,
    required this.keyPassword,
    required this.compatibleVersion,
  });

  final String hapSignToolJar;
  final String profile;
  final String keystore;
  final String certChain;
  final String keyAlias;
  final String keystorePassword;
  final String keyPassword;
  final String compatibleVersion;
}
