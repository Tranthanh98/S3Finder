#!/usr/bin/env bash
# Build S3Finder (macOS app + embedded S3FinderFileProvider.appex).
#
# Usage:
#   ./scripts/build.sh                  # Build Debug & open S3Finder.app
#   ./scripts/build.sh --release        # Build Release & open S3Finder.app
#   ./scripts/build.sh --install        # Build Release, install to /Applications/S3Finder.app & open
#   ./scripts/build.sh --test           # Run S3FinderCore unit tests before building
#   ./scripts/build.sh --no-open        # Build only, do not launch
#   FOREGROUND=1 ./scripts/build.sh     # Launch attached to this terminal to see logs
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG=""
INSTALL=0
OPEN_APP=1
RUN_TESTS=0

for arg in "$@"; do
  case "$arg" in
    --debug)    CONFIG="Debug" ;;
    --release)  CONFIG="Release" ;;
    --install)  INSTALL=1 ;;
    --no-open)  OPEN_APP=0 ;;
    --test)     RUN_TESTS=1 ;;
    -h|--help)
      sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown option: $arg (use --help)" >&2
      exit 1
      ;;
  esac
done

if [ -z "$CONFIG" ]; then
  if [ "$INSTALL" -eq 1 ]; then
    CONFIG="Release"
  else
    CONFIG="${CONFIG:-Debug}"
  fi
fi

if [ "$RUN_TESTS" -eq 1 ]; then
  echo "==> Running S3FinderCore tests"
  (cd "$ROOT/Packages/S3FinderCore" && swift test)
fi

echo "==> Building S3Finder ($CONFIG)"
xcodebuild build \
  -project "$ROOT/S3Finder.xcodeproj" \
  -scheme S3Finder \
  -configuration "$CONFIG" \
  -destination 'platform=macOS' \
  -allowProvisioningUpdates \
  -quiet

PRODUCTS="$(xcodebuild \
  -project "$ROOT/S3Finder.xcodeproj" \
  -scheme S3Finder \
  -configuration "$CONFIG" \
  -destination 'platform=macOS' \
  -showBuildSettings 2>/dev/null \
  | awk -F' = ' '$1 ~ /^ *BUILT_PRODUCTS_DIR$/ { print $2; exit }')"

APP="$PRODUCTS/S3Finder.app"
if [ ! -d "$APP" ]; then
  echo "error: built app not found at $APP" >&2
  exit 1
fi

echo "==> Built: $APP"

TARGET_APP="$APP"
if [ "$INSTALL" -eq 1 ]; then
  TARGET_APP="/Applications/S3Finder.app"
  echo "==> Installing to $TARGET_APP"
  pkill -x S3Finder >/dev/null 2>&1 || true
  rm -rf "$TARGET_APP"
  ditto "$APP" "$TARGET_APP"

  # Unregister and remove DerivedData Debug/Release app bundles so macOS LaunchServices
  # and pluginkit only see the single installed /Applications/S3Finder.app.
  PRODUCTS_ROOT="$(dirname "$PRODUCTS")"
  for cfg in Debug Release; do
    STALE_APP="$PRODUCTS_ROOT/$cfg/S3Finder.app"
    if [ -d "$STALE_APP" ]; then
      if [ -d "$STALE_APP/Contents/PlugIns/S3FinderFileProvider.appex" ]; then
        pluginkit -r "$STALE_APP/Contents/PlugIns/S3FinderFileProvider.appex" >/dev/null 2>&1 || true
      fi
      rm -rf "$STALE_APP"
    fi
  done

  # Re-register the embedded File Provider extension from /Applications.
  if [ -d "$TARGET_APP/Contents/PlugIns/S3FinderFileProvider.appex" ]; then
    pluginkit -a "$TARGET_APP/Contents/PlugIns/S3FinderFileProvider.appex" >/dev/null 2>&1 || true
  fi
fi

if [ "$OPEN_APP" -eq 1 ]; then
  echo "==> Opening $TARGET_APP"
  if [ -n "${FOREGROUND:-}" ]; then
    exec "$TARGET_APP/Contents/MacOS/S3Finder"
  fi
  open "$TARGET_APP"
fi
