#!/usr/bin/env bash
# Remove generated S3Finder build artifacts.
#
# Usage:
#   ./scripts/clean.sh              # remove build artifacts
#   ./scripts/clean.sh --dry-run    # show what would be removed
#   ./scripts/clean.sh --installed  # also remove /Applications/S3Finder.app
#
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
USER_HOME="$(cd ~ && pwd)"
DRY_RUN=0
REMOVE_INSTALLED=0

for arg in "$@"; do
  case "$arg" in
    --dry-run)  DRY_RUN=1 ;;
    --installed) REMOVE_INSTALLED=1 ;;
    -h|--help)
      sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown option: $arg (use --help)" >&2
      exit 1
      ;;
  esac
done

TARGETS=()

# Swift Package Manager build products in the repository.
PACKAGE_BUILD="$ROOT/Packages/S3FinderCore/.build"
if [ -d "$PACKAGE_BUILD" ]; then
  TARGETS+=("$PACKAGE_BUILD")
fi

# Xcode's DerivedData for this project. Match only S3Finder-* directories.
DERIVED_DATA="$USER_HOME/Library/Developer/Xcode/DerivedData"
if [ -d "$DERIVED_DATA" ]; then
  while IFS= read -r path; do
    TARGETS+=("$path")
  done < <(find "$DERIVED_DATA" -mindepth 1 -maxdepth 1 -type d -name 'S3Finder-*' -print)
fi

if [ "$REMOVE_INSTALLED" -eq 1 ] && [ -d "/Applications/S3Finder.app" ]; then
  TARGETS+=("/Applications/S3Finder.app")
fi

if [ "${#TARGETS[@]}" -eq 0 ]; then
  echo "Nothing to clean."
  exit 0
fi

if [ "$DRY_RUN" -eq 1 ]; then
  echo "Would remove:"
  printf '  %s\n' "${TARGETS[@]}"
  exit 0
fi

echo "Removing:"
printf '  %s\n' "${TARGETS[@]}"

for target in "${TARGETS[@]}"; do
  rm -rf -- "$target"
done

echo "S3Finder build artifacts cleaned."
