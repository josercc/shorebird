#!/usr/bin/env bash
# Dump selector id → name map from AOT+TFA app.dill.
# Usage: dump_selector_map.sh <app.dill> <out.json> [--compact]
#
# Requires FLUTTER_ROOT pointing at an OHOS Flutter SDK that vendors
# engine/src/flutter/third_party/dart (for package:kernel / package:vm).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
FLUTTER_ROOT="${FLUTTER_ROOT:-${FLUTTER:-}}"
if [[ -z "$FLUTTER_ROOT" ]]; then
  echo "ERR: set FLUTTER_ROOT to the OHOS Flutter SDK" >&2
  exit 2
fi
DART="${DART:-$FLUTTER_ROOT/bin/cache/dart-sdk/bin/dart}"
PC="${DART_PACKAGE_CONFIG:-$FLUTTER_ROOT/engine/src/flutter/third_party/dart/.dart_tool/package_config.json}"
if [[ $# -lt 2 ]]; then
  echo "Usage: $0 <app.dill> <out.json> [--compact]" >&2
  exit 2
fi
if [[ ! -f "$PC" ]]; then
  echo "WARN: missing $PC — selector dump skipped" >&2
  exit 3
fi
DILL="$1"
export DUMP_SELECTOR_SHA256
DUMP_SELECTOR_SHA256="$(shasum -a 256 "$DILL" | awk '{print $1}')"
exec "$DART" --packages="$PC" "$ROOT/dump_selector_map.dart" "$@"
