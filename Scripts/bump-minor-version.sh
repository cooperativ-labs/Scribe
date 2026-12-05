#!/usr/bin/env bash
# Set Scribe's marketing and build versions to 0.YYMMDDHHMM.0 in UTC.
# Usage: Scripts/bump-minor-version.sh
#
# This intentionally mirrors Latch's release-version convention: one reviewed,
# timestamp-derived source version is committed before a release is packaged.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
info_plist="$repo_root/Scribe/App/Info.plist"
timestamp="$(date -u +%y%m%d%H%M)"
next_version="0.${timestamp}.0"

marketing_version="$(plutil -extract CFBundleShortVersionString raw -o - "$info_plist")"
build_version="$(plutil -extract CFBundleVersion raw -o - "$info_plist")"
if [[ "$marketing_version" == "$next_version" || "$build_version" == "$next_version" ]]; then
  echo "Refusing to reuse version $next_version; run again after the minute changes." >&2
  exit 1
fi

plutil -replace CFBundleShortVersionString -string "$next_version" "$info_plist"
plutil -replace CFBundleVersion -string "$next_version" "$info_plist"

echo "Updated Scribe marketing and build versions to $next_version"
