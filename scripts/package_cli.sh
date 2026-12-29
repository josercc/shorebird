#!/usr/bin/env bash
# Build a FlutterPatch CLI install archive for the current host OS/arch.
#
# Usage:
#   ./scripts/package_cli.sh [output_dir]
#
# Optional env:
#   CLI_TARGET=windows-arm64   # overrides host OS/arch detection (used by CI)
#
# Produces:
#   flutterpatch-cli-<version>-<os>-<arch>.zip|.tar.gz
#
# Layout inside the archive:
#   flutterpatch/
#     bin/flutterpatch[.exe]
#     bin/internal/flutter.version
#     tool/ohos_hotfix/          # dbc + linker pipeline (Python)
#     INSTALL.txt
#
# One-click install (after publishing to cli_releases):
#   curl -fsSL https://<site>/downloads/install_cli.sh | bash
#
# Manual: extract to ~/.flutterpatch, add .../bin to PATH.
# Flutter SDKs: flutterpatch flutter install|use <version>

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="${1:-$ROOT/dist/cli}"
mkdir -p "$OUT_DIR"

VERSION="$(
  dart -e "import 'dart:io'; print(File('$ROOT/packages/shorebird_cli/pubspec.yaml').readAsStringSync().split('\n').firstWhere((l) => l.startsWith('version:')).split(':').last.trim());" \
    2>/dev/null || true
)"
if [[ -z "${VERSION:-}" ]]; then
  VERSION="$(grep -E '^version:' "$ROOT/packages/shorebird_cli/pubspec.yaml" | head -1 | awk '{print $2}')"
fi
FLUTTER_VERSION="$(tr -d '[:space:]' < "$ROOT/bin/internal/flutter.version")"

# Normalize uname / Windows arch strings to x64|arm64.
normalize_arch() {
  case "$(echo "$1" | tr '[:upper:]' '[:lower:]')" in
    x86_64|amd64|x64) echo x64 ;;
    aarch64|arm64) echo arm64 ;;
    *) echo "$1" ;;
  esac
}

# Detect OS/arch of the machine we are packaging for.
# On Windows ARM, Git Bash is often an x64 binary under emulation, so
# `uname -m` reports x86_64 — prefer CLI_TARGET or native OS arch instead.
if [[ -n "${CLI_TARGET:-}" ]]; then
  OS="${CLI_TARGET%-*}"
  ARCH="$(normalize_arch "${CLI_TARGET#*-}")"
else
  OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
  case "$OS" in
    darwin) OS=macos ;;
    mingw*|msys*|cygwin*) OS=windows ;;
  esac

  ARCH=""
  if [[ "$OS" == "windows" ]]; then
    # RuntimeInformation.OSArchitecture is the host OS, not the current process.
    WIN_ARCH="$(
      powershell.exe -NoProfile -Command \
        '[System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()' \
        2>/dev/null | tr -d '[:space:]' || true
    )"
    ARCH="$(normalize_arch "$WIN_ARCH")"
  fi
  case "$ARCH" in
    x64|arm64) ;;
    *) ARCH="$(normalize_arch "$(uname -m)")" ;;
  esac
fi

case "$ARCH" in
  x64|arm64) ;;
  *)
    echo "Unsupported architecture: ${ARCH:-unknown} (CLI_TARGET=${CLI_TARGET:-})" >&2
    exit 1
    ;;
esac
case "$OS" in
  linux|macos|windows) ;;
  *)
    echo "Unsupported OS: ${OS:-unknown} (CLI_TARGET=${CLI_TARGET:-})" >&2
    exit 1
    ;;
esac

echo "==> Target: ${OS}-${ARCH}"

STAGE="$OUT_DIR/stage/flutterpatch"
rm -rf "$OUT_DIR/stage"
mkdir -p "$STAGE/bin/internal"

echo "==> pub get (workspace)"
(cd "$ROOT" && dart pub get)

# packageVersion is generated into lib/src/version.dart from pubspec.yaml.
# Archive names use pubspec; --version uses version.dart — keep them in sync.
echo "==> build_runner (sync lib/src/version.dart → ${VERSION})"
(cd "$ROOT/packages/shorebird_cli" && dart run build_runner build)
if ! grep -q "packageVersion = '${VERSION}'" "$ROOT/packages/shorebird_cli/lib/src/version.dart"; then
  echo "Error: version.dart does not match pubspec version ${VERSION}" >&2
  cat "$ROOT/packages/shorebird_cli/lib/src/version.dart" >&2
  exit 1
fi

BIN_NAME="flutterpatch"
if [[ "$OS" == "windows" ]]; then
  BIN_NAME="flutterpatch.exe"
fi

echo "==> dart compile exe → $STAGE/bin/$BIN_NAME"
(cd "$ROOT" && dart compile exe \
  packages/shorebird_cli/bin/shorebird.dart \
  -o "$STAGE/bin/$BIN_NAME")

cp "$ROOT/bin/internal/flutter.version" "$STAGE/bin/internal/flutter.version"
if [[ -f "$ROOT/bin/internal/engine.version" ]]; then
  cp "$ROOT/bin/internal/engine.version" "$STAGE/bin/internal/engine.version"
fi

# Vendored OHOS hotfix pipeline (dbc + linker). Resolved at runtime via
# ~/.flutterpatch/tool/ohos_hotfix or FLUTTERPATCH_OHOS_HOTFIX_HOME.
HOTFIX_SRC="$ROOT/packages/shorebird_cli/tool/ohos_hotfix"
if [[ -f "$HOTFIX_SRC/run_pipeline.py" ]]; then
  echo "==> copy tool/ohos_hotfix"
  mkdir -p "$STAGE/tool"
  rm -rf "$STAGE/tool/ohos_hotfix"
  cp -R "$HOTFIX_SRC" "$STAGE/tool/ohos_hotfix"
else
  echo "Warning: missing $HOTFIX_SRC (ohos patch will fail)" >&2
fi

cat > "$STAGE/INSTALL.txt" <<EOF
FlutterPatch CLI ${VERSION}
Platform: ${OS}-${ARCH}
Pinned Shorebird Flutter revision: ${FLUTTER_VERSION}

One-click install (recommended)
-------------------------------
macOS / Linux:
  curl -fsSL https://<your-site>/downloads/install_cli.sh | bash

Windows (PowerShell):
  iwr -UseBasicParsing https://<your-site>/downloads/install_cli.ps1 | iex

Dev / offline: extract this archive manually (see below).
install.sh / install.ps1 skip if the CLI binary already exists;
use --force / -Force to upgrade.

Manual install
--------------
1. Extract this archive somewhere permanent, e.g.:
     macOS/Linux: ~/.flutterpatch
     Windows:     %USERPROFILE%\\.flutterpatch
2. Add the bin/ directory to your PATH.
3. Open a new terminal and run:
     flutterpatch --help
     flutterpatch flutter use <version>
     flutterpatch doctor

Notes
-----
- This package is an AOT binary + flutter.version pin + tool/ohos_hotfix
  (HarmonyOS dbc/linker pipeline for release baseline + patch zip).
- The install script clones the Shorebird Flutter SDK into:
     ~/.flutterpatch/bin/cache/flutter/<revision>
  (or on first release/patch if you passed --skip-flutter).
- Set FLUTTERPATCH_TOKEN and run flutterpatch init (writes flutterpatch.yaml)
  before release/patch.
- Upgrade with: flutterpatch upgrade
  (re-runs the install script with --force --skip-path).
EOF

ARCHIVE_BASE="flutterpatch-cli-${VERSION}-${OS}-${ARCH}"
if [[ "$OS" == "windows" ]]; then
  ARCHIVE="$OUT_DIR/${ARCHIVE_BASE}.zip"
  rm -f "$ARCHIVE"
  # Prefer zip(1). Do NOT use Windows tar/bsdtar: absolute paths like
  # D:\... are treated as remote hosts ("Cannot connect to D:"), and even
  # relative -f names get resolved back to drive-letter paths.
  if command -v zip >/dev/null 2>&1; then
    (cd "$OUT_DIR/stage" && zip -qr "../${ARCHIVE_BASE}.zip" flutterpatch)
  else
    # PowerShell accepts mixed / and \ paths from GITHUB_WORKSPACE.
    powershell.exe -NoProfile -Command \
      "Compress-Archive -LiteralPath '${OUT_DIR//\'/\'\'}/stage/flutterpatch' -DestinationPath '${ARCHIVE//\'/\'\'}' -Force"
  fi
else
  ARCHIVE="$OUT_DIR/${ARCHIVE_BASE}.tar.gz"
  rm -f "$ARCHIVE"
  (cd "$OUT_DIR/stage" && tar -czf "../${ARCHIVE_BASE}.tar.gz" flutterpatch)
fi

echo "==> Done: $ARCHIVE"
ls -lh "$ARCHIVE"
