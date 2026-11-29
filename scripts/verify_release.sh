#!/usr/bin/env bash
set -euo pipefail

app_dir="${1:-}"
expected_version="${2:-}"
if [[ -z "$app_dir" || -z "$expected_version" ]]; then
  echo "用法：scripts/verify_release.sh <TextFlash.app> <x.y.z>" >&2
  exit 2
fi

fail() {
  echo "发布验收失败：$*" >&2
  exit 1
}

plist="$app_dir/Contents/Info.plist"
executable="$app_dir/Contents/MacOS/TextFlash"
icon="$app_dir/Contents/Resources/AppIcon.icns"
resources="$app_dir/Contents/Resources/TextFlash_TextFlash.bundle"
tools="$app_dir/Contents/Resources/Tools"
sound="$resources/Contents/Resources/ExpansionSuccess.wav"

[[ -f "$plist" ]] || fail "缺少 Info.plist：$plist"
[[ -x "$executable" ]] || fail "缺少可执行文件：$executable"
[[ -s "$icon" ]] || fail "缺少应用图标：$icon"
[[ -d "$resources" ]] || fail "缺少资源包：$resources"
[[ -s "$sound" ]] || fail "缺少展开提示音：$sound"
[[ -x "$tools/textflash-backup.sh" ]] || fail "缺少可执行备份脚本：$tools/textflash-backup.sh"
[[ -x "$tools/textflash-restore.sh" ]] || fail "缺少可执行恢复脚本：$tools/textflash-restore.sh"

actual_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")" \
  || fail "无法读取 CFBundleShortVersionString"
[[ "$actual_version" == "$expected_version" ]] \
  || fail "版本号不符：期望 $expected_version，实际 $actual_version"

actual_bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")" \
  || fail "无法读取 CFBundleIdentifier"
[[ "$actual_bundle_id" == "com.nekutai.textflash" ]] \
  || fail "bundle id 不符：$actual_bundle_id"

actual_min_system="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$plist")" \
  || fail "无法读取 LSMinimumSystemVersion"
[[ "$actual_min_system" == "13.0" ]] \
  || fail "最低系统版本不符：$actual_min_system"

actual_ui_element="$(/usr/libexec/PlistBuddy -c 'Print :LSUIElement' "$plist")" \
  || fail "无法读取 LSUIElement"
[[ "$actual_ui_element" == "true" ]] \
  || fail "LSUIElement 不适配菜单栏应用：$actual_ui_element"

codesign --verify --deep --strict "$app_dir" || fail "代码签名校验失败：$app_dir"
if codesign -dv "$app_dir" 2>&1 | grep -Fq 'Signature=adhoc'; then
  fail "发布应用不能使用 ad-hoc 签名"
fi
echo "发布应用验收通过：$app_dir ($expected_version)"
