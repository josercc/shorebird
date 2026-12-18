// flutterpatch: ownership=REPLACE
import 'package:mason_logger/mason_logger.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/platform.dart';
import 'package:shorebird_cli/src/shorebird_command.dart';
import 'package:shorebird_cli/src/shorebird_process.dart';

/// {@template upgrade_command}
/// `flutterpatch upgrade`
///
/// Re-runs the one-click installer with `--force` to install the latest CLI
/// package. Flutter SDK cache is left alone (`--skip-flutter`); shell rc files
/// are not modified (`--skip-path`).
///
/// Downloads [install_cli.sh] / [install_cli.ps1] from the FlutterPatch site
/// first (never `curl | bash`), then executes the script so a failed download
/// cannot be reported as a successful upgrade.
/// {@endtemplate}
class UpgradeCommand extends ShorebirdCommand {
  /// {@macro upgrade_command}
  UpgradeCommand();

  @override
  String get description => 'Upgrade your copy of FlutterPatch.';

  /// Name of the command.
  static const String commandName = 'upgrade';

  /// Official macOS/Linux installer (site public path; see flutterpatch site_store).
  static const String defaultInstallScriptUrl =
      'https://flutterpatch.cn/downloads/install_cli.sh';

  /// Official Windows installer.
  static const String defaultInstallScriptUrlWindows =
      'https://flutterpatch.cn/downloads/install_cli.ps1';

  /// Env override for the installer script URL.
  static const String installUrlEnvVar = 'FLUTTERPATCH_INSTALL_URL';

  @override
  String get name => commandName;

  @override
  Future<int> run() async {
    final installUrl = _resolveInstallScriptUrl();
    logger
      ..info('Upgrading FlutterPatch via installer…')
      ..detail('Installer: $installUrl');

    final int exitCode;
    try {
      if (platform.isWindows) {
        exitCode = await _runWindowsInstaller(installUrl);
      } else {
        exitCode = await _runUnixInstaller(installUrl);
      }
    } on Exception catch (error) {
      logger.err('Upgrade failed: $error');
      return ExitCode.software.code;
    }

    if (exitCode != ExitCode.success.code) {
      logger.err('Upgrade failed (exit code $exitCode).');
      return exitCode;
    }

    logger.info('FlutterPatch upgraded successfully.');
    return ExitCode.success.code;
  }

  String _resolveInstallScriptUrl() {
    final fromEnv = platform.environment[installUrlEnvVar]?.trim();
    if (fromEnv != null && fromEnv.isNotEmpty) {
      return fromEnv;
    }
    return platform.isWindows
        ? defaultInstallScriptUrlWindows
        : defaultInstallScriptUrl;
  }

  /// Download the installer to a temp file, then run it.
  ///
  /// Uses `set -euo pipefail` and checks curl before bash so a GitHub/CDN
  /// reset cannot yield exit 0 with an empty script.
  Future<int> _runUnixInstaller(String installUrl) {
    final environment = Map<String, String>.of(platform.environment)
      ..[installUrlEnvVar] = installUrl;

    // Bypass proxy by default (same as install_cli.sh curl_fp) unless opted in.
    const curlProxy =
        r'if [ "${FLUTTERPATCH_CURL_USE_PROXY:-}" = "1" ]; then CURL_PROXY=(); '
        r'else CURL_PROXY=(--proxy "" --noproxy "*"); fi; ';

    return process.stream(
      'bash',
      [
        '-c',
        // ignore: lines_longer_than_80_chars
        'set -euo pipefail; '
            '$curlProxy'
            'tmp="\${TMPDIR:-/tmp}/flutterpatch-upgrade-\$\$.sh"; '
            'trap \'rm -f "\$tmp"\' EXIT; '
            'echo "Downloading installer…"; '
            'curl "\${CURL_PROXY[@]}" -fsSL '
            '--connect-timeout 15 --max-time 120 --retry 3 --retry-delay 2 '
            '-o "\$tmp" "\$$installUrlEnvVar"; '
            'test -s "\$tmp"; '
            'bash "\$tmp" --force --skip-path --skip-flutter',
      ],
      environment: environment,
    );
  }

  Future<int> _runWindowsInstaller(String installUrl) {
    final environment = Map<String, String>.of(platform.environment)
      ..[installUrlEnvVar] = installUrl;

    // Download to a temp .ps1 then invoke with -Force -SkipPath -SkipFlutter
    // (iex alone cannot pass parameters cleanly).
    const command =
        r'''
$ErrorActionPreference = 'Stop'
$url = $env:FLUTTERPATCH_INSTALL_URL
if (-not $url) { throw 'FLUTTERPATCH_INSTALL_URL is empty' }
$tmp = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), ('flutterpatch-upgrade-' + [guid]::NewGuid().ToString() + '.ps1'))
try {
  Write-Host 'Downloading installer…'
  Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $tmp
  if (-not (Test-Path -LiteralPath $tmp) -or ((Get-Item -LiteralPath $tmp).Length -le 0)) {
    throw "Downloaded installer is empty: $url"
  }
  & $tmp -Force -SkipPath -SkipFlutter
  exit $LASTEXITCODE
} finally {
  Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
}
''';

    return process.stream(
      'powershell',
      ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', command],
      environment: environment,
    );
  }
}
