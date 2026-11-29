#!/usr/bin/env bash
set -euo pipefail

app_dir="${1:-}"
expected_version="${2:-}"
if [[ -z "$app_dir" || -z "$expected_version" ]]; then
  echo "用法：scripts/verify_release.sh <TextFlash.app> <x.y.z>" >&2
  exit 2
fi

plist="$app_dir/Contents/Info.plist"
executable="$app_dir/Contents/MacOS/TextFlash"
icon="$app_dir/Contents/Resources/AppIcon.icns"
resources="$app_dir/Contents/Resources/TextFlash_TextFlash.bundle"
tools="$app_dir/Contents/Resources/Tools"
sound="$resources/ExpansionSuccess.wav"
test -f "$plist"
test -x "$executable"
test -s "$icon"
test -d "$resources"
test -s "$sound"
test -x "$tools/textflash-backup.sh"
test -x "$tools/textflash-restore.sh"

[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")" == "$expected_version" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")" == "com.nekutai.textflash" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$plist")" == "13.0" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :LSUIElement' "$plist")" == "true" ]]
codesign --verify --deep --strict "$app_dir"
if codesign -dv "$app_dir" 2>&1 | grep -Fq 'Signature=adhoc'; then
  echo "发布应用不能使用 ad-hoc 签名。" >&2
  exit 1
fi
echo "发布应用验收通过：$app_dir ($expected_version)"
