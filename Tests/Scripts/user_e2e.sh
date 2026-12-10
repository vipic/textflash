#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
manifest="$root/Tests/Scripts/user_e2e"
cases="$manifest"_cases.tsv
profile=background
case "${1:-}" in
    --desktop) profile=desktop; shift ;;
    --external) profile=external; cases="$manifest"_external.tsv; shift ;;
    --artifacts) profile=artifacts; cases="$manifest"_artifacts.tsv; shift ;;
esac
cd "$root"
awk -F '\t' '
    FNR == 1 { files++ }
    NF != 2 || $1 !~ /^[a-z][a-z0-9-]*$/ || $2 == "" || seen[$1]++ { failed = 1 }
    END { if (files != ARGC - 1 || failed) exit 1 }
' "$manifest"_cases.tsv "$manifest"_external.tsv "$manifest"_artifacts.tsv
# 默认只允许这几类已知不接触桌面的案例。新增案例须显式归类。
is_background_case() {
    case "$1" in
        cli-help|cli-empty|cli-import|cli-invalid|cli-backup|restore|release-gate|policy-window|policy-missing|policy-menu) return 0 ;;
        *) return 1 ;;
    esac
}
enabled_cases() {
    local id title
    while IFS=$'\t' read -r id title; do
        if [[ "$profile" != background ]] || is_background_case "$id"; then
            printf '%s\t%s\n' "$id" "$title"
        fi
    done < "$cases"
}
case "${1:-}" in
    --validate) [[ $# == 1 ]]; exit $? ;;
    --list) [[ $# == 1 ]] || exit 2; enabled_cases; exit 0 ;;
esac
for id in "$@"; do
    awk -F '\t' -v id="$id" '$1 == id { found=1 } END { exit !found }' "$cases" ||
        { printf '未知案例 %s\n' "$id" >&2; exit 2; }
    if [[ "$profile" == background ]] && ! is_background_case "$id"; then
        printf '案例 %s 需要桌面焦点。请在空闲时执行 mise run e2e -- --desktop %s。\n' "$id" "$id" >&2
        exit 2
    fi
done

umask 077
scratch="$(mktemp -d "${TMPDIR:-/tmp}/textflash-e2e.XXXXXXXX")"
default_report="$root/.local/e2e-report.md"
if [[ "$profile" != background ]]; then default_report="$root/.local/e2e-$profile-report.md"; fi
report="${TEXTFLASH_E2E_REPORT:-$default_report}"
target_pid=""
fixture_pid=""
witness_pid=""
installed_app=""
resume_dev=""
cleanup() {
    if [[ -n "$witness_pid" ]]; then kill "$witness_pid" 2>/dev/null || true; fi
    if [[ -n "$fixture_pid" ]]; then kill "$fixture_pid" 2>/dev/null || true; wait "$fixture_pid" 2>/dev/null || true; fi
    if [[ -n "$target_pid" ]]; then kill "$target_pid" 2>/dev/null || true; wait "$target_pid" 2>/dev/null || true; fi
    if [[ -n "$installed_app" && -n "${fixture_bin:-}" ]]; then
        local installed_pid
        installed_pid="$("$fixture_bin" --installed-pid "$installed_app" 2>/dev/null)" &&
            kill "$installed_pid" 2>/dev/null || true
    fi
    if [[ -n "$resume_dev" ]]; then
        env -u TEXTFLASH_E2E_STORAGE -u TEXTFLASH_E2E_DEFAULTS open -g --env TEXTFLASH_BACKGROUND_LAUNCH=1 "$resume_dev" || true
    fi
    if [[ -n "${TEXTFLASH_E2E_DEFAULTS:-}" ]]; then
        defaults delete "$TEXTFLASH_E2E_DEFAULTS" >/dev/null 2>&1 || true
    fi
    rm -rf -- "$scratch"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p "$(dirname "$report")"
staged="$scratch/report.md"
printf '# TextFlash E2E 报告\n\n模式 `%s`，提交 `%s`，运行时间 %s。\n\n| 案例 | 结果 | 说明 |\n| --- | --- | --- |\n' \
    "$profile" "$(git rev-parse --short HEAD)" "$(date -u '+%Y-%m-%d %H:%M:%S UTC')" > "$staged"

passes=0 failures=0 blocks=0
record() {
    printf '| %s | %s | %s |\n' "$1" "$2" "$3" >> "$staged"
    case "$2" in
        通过) passes=$((passes + 1)) ;;
        失败) failures=$((failures + 1)) ;;
        阻塞) blocks=$((blocks + 1)) ;;
    esac
}
selected() {
    local wanted="$1" id
    shift
    [[ $# == 0 ]] && return 0
    for id in "$@"; do [[ "$id" == "$wanted" ]] && return 0; done
    return 1
}

export TEXTFLASH_E2E_STORAGE="$scratch/data"
export TEXTFLASH_E2E_DEFAULTS="com.nekutai.textflash.e2e-prefs.${scratch##*.}"
export TEXTFLASH_BACKGROUND_LAUNCH=1
mkdir "$TEXTFLASH_E2E_STORAGE"
cli="$root/.build/debug/TextFlash"
cat > "$scratch/fixture.json" <<'JSON'
{"groups":[{"id":"11111111-1111-1111-1111-111111111111","name":"E2E","snippets":[{"id":"22222222-2222-2222-2222-222222222222","abbreviation":"tfqax","expandedText":"TF-E2E-EXPANDED","description":"E2E"}]}]}
JSON
printf '{"groups":[]}\n' > "$scratch/empty.json"
printf '{"groups":"bad"}\n' > "$scratch/invalid.json"

cli_run() { "$cli" "$@" > "$scratch/cli.log" 2>&1; }
seed() { cli_run import snippets "$scratch/fixture.json"; }
export_snippets() { cli_run export snippets --output "$1"; }
json_value() { /usr/bin/plutil -extract "$2" raw "$1"; }
check_fixture() {
    [[ "$(json_value "$1" groups.0.name)" == E2E &&
       "$(json_value "$1" groups.0.snippets.0.abbreviation)" == tfqax &&
       "$(json_value "$1" groups.0.snippets.0.expandedText)" == TF-E2E-EXPANDED ]]
}

build_ok=false
if mise run build > "$scratch/build.log" 2>&1; then build_ok=true; fi

source "$root/scripts/lib/signing.sh"
prepare_bundle() {
    local bundle="$1" executable="$2" identifier="$3"
    mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources" &&
    cp "$root/.build/debug/$executable" "$bundle/Contents/MacOS/" &&
    cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$identifier</string>
<key>CFBundleExecutable</key><string>$executable</string>
<key>CFBundleName</key><string>$executable</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
</dict></plist>
PLIST
}

desktop_reason=""
desktop_ready=false
launch_driver() {
    local result="$TEXTFLASH_E2E_STORAGE/driver-result" status attempt
    rm -f -- "$result" || return 2
    open -g -n -F --env "TEXTFLASH_E2E_STORAGE=$TEXTFLASH_E2E_STORAGE" \
        --env "TEXTFLASH_E2E_DEFAULTS=$TEXTFLASH_E2E_DEFAULTS" \
        --env "TEXTFLASH_E2E_DRIVER_RESULT=$result" "$target_app" --args "$@" || return 2
    for attempt in {1..160}; do
        if [[ -f "$result" ]]; then
            status="$(cat "$result")"
            case "$status" in 0|1|2|3|4|5|6) return "$status" ;; *) return 2 ;; esac
        fi
        sleep 0.1
    done
    return 2
}

drive() {
    if [[ "${driver_mode:-direct}" == launch ]]; then launch_driver "$@"
    else "$driver_bin" "$@"; fi
}

prepare_desktop() {
    fixture_app="$scratch/Fixture.app"
    target_app="$scratch/TextFlash Dev.app"
    local dev_app="${TEXTFLASH_E2E_DEV_APP:-$HOME/Applications/TextFlash Dev.app}"
    local dev_pid attempt requirement copy_requirement
    desktop_reason="缺少已签名的 TextFlash Dev"
    [[ -d "$dev_app" ]] && codesign --verify --strict "$dev_app" || return 1
    [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$dev_app/Contents/Info.plist")" == com.nekutai.textflash.dev ]] || return 1
    requirement="$(codesign -dr - "$dev_app" 2>&1 | sed -n 's/^designated => //p')"
    [[ "$requirement" == *"certificate leaf"* ]] || return 1
    desktop_reason="测试窗口组装失败"
    prepare_bundle "$fixture_app" TextFlashE2E com.nekutai.e2e-fixture || return 1
    desktop_reason="无法复制 Dev 应用"
    ditto "$dev_app" "$target_app" || return 1
    desktop_reason="无法替换测试副本的编译产物"
    driver_bin="$target_app/Contents/MacOS/TextFlash"
    cp "$cli" "$driver_bin" || return 1
    rm -rf -- "$target_app/Contents/Resources/TextFlash_TextFlash.bundle" || return 1
    cp -R "$root/.build/debug/TextFlash_TextFlash.bundle" "$target_app/Contents/Resources/" || return 1
    desktop_reason="无法用现有证书签名测试应用"
    sign_app "$fixture_app" && sign_app "$target_app" || return 1
    desktop_reason="测试副本的签名不满足已安装 Dev 的签名要求"
    codesign --verify --strict "$target_app" || return 1
    copy_requirement="$(codesign -dr - "$target_app" 2>&1 | sed -n 's/^designated => //p')"
    [[ "$copy_requirement" == "$requirement" ]] || return 1
    fixture_bin="$fixture_app/Contents/MacOS/TextFlashE2E"
    desktop_reason="Dev 身份未获系统辅助功能或发送事件授权"
    if "$driver_bin" --e2e-permissions; then
        driver_mode=direct
    elif launch_driver --e2e-permissions; then
        driver_mode=launch
    else
        return 1
    fi
    desktop_reason="无法暂停当前 Dev 或另有 TextFlash 正在监听"
    if dev_pid="$("$fixture_bin" --installed-pid "$dev_app")"; then
        kill -TERM "$dev_pid" || return 1
        resume_dev="$dev_app"
        for attempt in {1..30}; do
            if ! kill -0 "$dev_pid" 2>/dev/null; then break; fi
            sleep 0.1
        done
    fi
    "$fixture_bin" --other-instance || return 1
    desktop_reason="隔离片段初始化失败"
    seed || return 1
    desktop_reason="隔离应用未能启动"
    installed_app="$target_app"
    open -g -n -F --env "TEXTFLASH_E2E_STORAGE=$TEXTFLASH_E2E_STORAGE" \
        --env "TEXTFLASH_E2E_DEFAULTS=$TEXTFLASH_E2E_DEFAULTS" \
        --env TEXTFLASH_BACKGROUND_LAUNCH=1 "$target_app" || return 1
    for attempt in {1..50}; do
        if target_pid="$("$fixture_bin" --installed-pid "$target_app")"; then break; fi
        sleep 0.2
    done
    # 成功定位后交由普通进程清理分支处理。
    if [[ -n "$target_pid" ]]; then installed_app=""; fi
    sleep 1
    [[ -n "$target_pid" ]] && kill -0 "$target_pid" || return 1
    desktop_ready=true
}

case_cli() {
    local before="$scratch/before.json" after="$scratch/after.json" original="$scratch/original.json"
    case "$1" in
        cli-help) cli_run --help && rg -q 'export snippets' "$scratch/cli.log" ;;
        cli-empty) cli_run import snippets "$scratch/empty.json" && export_snippets "$after" &&
            [[ "$(json_value "$after" groups)" == 1 && "$(json_value "$after" groups.0.snippets)" == 0 ]] ;;
        cli-import) seed && export_snippets "$after" && check_fixture "$after" ;;
        cli-invalid) seed && export_snippets "$before" &&
            ! cli_run import snippets "$scratch/invalid.json" && export_snippets "$after" && cmp -s "$before" "$after" ;;
        cli-backup)
            seed && export_snippets "$before" && cli_run import snippets "$scratch/empty.json" || return 1
            # 只恢复内容与覆盖前快照完全一致的合成备份。
            local file found=false
            for file in "$TEXTFLASH_E2E_STORAGE"/Backups/*.json; do
                if cmp -s "$before" "$file"; then cp "$file" "$original"; found=true; break; fi
            done
            "$found" && cli_run import snippets "$original" && export_snippets "$after" && cmp -s "$before" "$after"
            ;;
    esac
}

ensure_desktop() {
    if ! "$build_ok"; then desktop_reason="调试构建失败"; return 1; fi
    if ! "$desktop_ready" && [[ -z "$desktop_reason" ]]; then prepare_desktop > "$scratch/desktop.log" 2>&1 || true; fi
    "$desktop_ready"
}

record_driver() {
    local label="$1" code=0
    shift
    drive "$@" > "$scratch/driver.log" 2>&1 || code=$?
    case "$code" in
        0) record "$label" 通过 "桌面操作与断言通过" ;;
        1) record "$label" 失败 "桌面操作未达到预期结果" ;;
        3) record "$label" 失败 "未能打开或激活 TextFlash 目标窗口" ;;
        4) record "$label" 失败 "未找到或无法聚焦搜索控件" ;;
        5) record "$label" 失败 "搜索控件未收到预期测试输入" ;;
        6) record "$label" 失败 "搜索页面未提供预期结果" ;;
        *) record "$label" 阻塞 "应用、焦点、权限或测试定位条件未就绪" ;;
    esac
}

safe_test_account() {
    [[ -n "${TEXTFLASH_E2E_TEST_ACCOUNT:-}" && "$TEXTFLASH_E2E_TEST_ACCOUNT" == "$(id -un)" ]]
}

run_update() {
    local previous="$TEXTFLASH_E2E_PREVIOUS_APP" version="$TEXTFLASH_E2E_VERSION"
    local prev_version old_pid new_pid attempt
    prev_version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$previous/Contents/Info.plist")" || return 1
    [[ "$prev_version" != "$version" ]] || return 1
    "$root/scripts/verify_release.sh" "$previous" "$prev_version" || return 1
    installed_app="$scratch/upgrade/TextFlash.app"
    mkdir -p "$scratch/upgrade" "$scratch/download" || return 1
    ditto "$previous" "$installed_app" || return 1
    cp "$TEXTFLASH_E2E_DMG" "$scratch/download/candidate.dmg" || return 1
    "$cli" --e2e-update-helper > "$scratch/download/install.sh" || return 1
    open -g -n -F --env TEXTFLASH_BACKGROUND_LAUNCH=1 "$installed_app" || return 1
    old_pid=""
    for attempt in {1..50}; do
        if old_pid="$("$fixture_bin" --installed-pid "$installed_app")"; then break; fi
        sleep 0.2
    done
    [[ "$old_pid" =~ ^[1-9][0-9]*$ ]] && kill "$old_pid" || return 1
    bash "$scratch/download/install.sh" "$scratch/download/candidate.dmg" "$installed_app" \
        "$version" "$old_pid" "$scratch/update-state" || return 1
    "$root/scripts/verify_release.sh" "$installed_app" "$version" || return 1
    for attempt in {1..50}; do
        if new_pid="$("$fixture_bin" --installed-pid "$installed_app")" && [[ "$new_pid" != "$old_pid" ]]; then
            return 0
        fi
        sleep 0.2
    done
    return 1
}

start_witness() {
    local witness_app="$scratch/Witness.app" ready="$scratch/witness-result" attempt observed
    prepare_bundle "$witness_app" TextFlashE2E com.nekutai.e2e-witness && sign_app "$witness_app" || return 1
    open -n -F --env "TEXTFLASH_E2E_FIXTURE_RESULT=$ready" "$witness_app" --args witness || return 1
    for attempt in {1..80}; do
        witness_pid="$("$fixture_bin" --installed-pid "$witness_app")" || true
        if [[ -n "$witness_pid" && -f "$ready.ready" ]]; then
            observed="$(cat "$ready.ready")"
            [[ "$witness_pid" == "$observed" ]] && return 0
        fi
        sleep 0.1
    done
    return 1
}

while IFS=$'\t' read -r id title; do
    if [[ "$profile" == background ]] && ! is_background_case "$id"; then continue; fi
    selected "$id" "$@" || continue
    label="$id $title"
    case "$id" in
        cli-*)
            if ! "$build_ok"; then record "$label" 阻塞 "调试构建失败"
            elif case_cli "$id"; then record "$label" 通过 "已执行 CLI 并核对结果"
            else record "$label" 失败 "CLI 返回状态或数据断言不符"; fi ;;
        restore|release-gate)
            if mise run "test:$id" > "$scratch/$id.log" 2>&1; then record "$label" 通过 "已有隔离脚本通过"
            else record "$label" 失败 "已有隔离脚本返回错误"; fi ;;
        policy-*)
            case "$id" in
                policy-window) filter='windowInjectionRequiresNonsecureStandardWindow' ;;
                policy-missing) filter='missingFocusRequiresTwoNoValueResultsAndNonsecureInput' ;;
                policy-menu) filter='menuCaretMustMatchTheWholeTypedPrefix|menuItemTriggersSameWindowLookupWithoutAuthorizingMenuInput' ;;
            esac
            if mise run test -- --filter "$filter" > "$scratch/$id.log" 2>&1 &&
               rg -q 'Test run with [1-9][0-9]* tests? .*passed' "$scratch/$id.log"; then
                record "$label" 通过 "生产焦点判定规则的合成状态用例通过"
            else record "$label" 失败 "规则断言失败或过滤器未运行测试"; fi ;;
        native|secure|fixture-*)
            if ! ensure_desktop; then record "$label" 阻塞 "$desktop_reason"; continue; fi
            fixture_kind="${id#fixture-}"
            if [[ "$fixture_kind" == panel ]] && ! start_witness > "$scratch/witness.log" 2>&1; then
                if [[ -n "$witness_pid" ]]; then kill "$witness_pid" 2>/dev/null || true; fi
                witness_pid=""
                record "$label" 阻塞 "后台观察窗口未就绪"
                continue
            fi
            code=2
            native_reason="无法启动原生测试窗口"
            fixture_result="$scratch/$id-result"
            flags=(-n -F)
            if [[ "$fixture_kind" == panel ]]; then flags+=(-g); fi
            if open "${flags[@]}" --env "TEXTFLASH_E2E_FIXTURE_RESULT=$fixture_result" "$fixture_app" --args "$fixture_kind"; then
                native_reason="测试窗口没有取得键盘焦点"
                for attempt in {1..60}; do
                    if [[ -f "$fixture_result.ready" ]]; then
                        observed_pid="$(cat "$fixture_result.ready")"
                        if [[ "$observed_pid" =~ ^[1-9][0-9]*$ ]] &&
                            [[ "$("$fixture_bin" --installed-pid "$fixture_app")" == "$observed_pid" ]]; then
                            fixture_pid="$observed_pid"
                            break
                        fi
                    fi
                    sleep 0.1
                done
                if [[ -n "$fixture_pid" ]]; then native_reason="Dev 驱动未能将测试按键发到当前焦点"; fi
                driver_status=2
                if [[ -n "$fixture_pid" ]]; then
                    driver_status=0
                    send_args=(--e2e-fixture "$fixture_kind" "$fixture_pid")
                    if [[ "$fixture_kind" == panel ]]; then send_args+=("$witness_pid"); fi
                    drive "${send_args[@]}" > "$scratch/sender.log" 2>&1 || driver_status=$?
                fi
                if [[ "$driver_status" == 1 ]]; then code=1; fi
                if [[ "$driver_status" == 0 ]]; then
                    native_reason="测试窗口未返回字段断言"
                    for attempt in {1..100}; do
                        if [[ -f "$fixture_result" ]]; then code="$(cat "$fixture_result")"; break; fi
                        sleep 0.1
                    done
                fi
                if [[ -n "$fixture_pid" ]]; then kill "$fixture_pid" 2>/dev/null || true; fi
                fixture_pid=""
            fi
            if [[ "$fixture_kind" == panel && -n "$witness_pid" ]]; then
                kill "$witness_pid" 2>/dev/null || true
                witness_pid=""
            fi
            case "$code" in
                0) record "$label" 通过 "实际字段值符合预期" ;;
                1) record "$label" 失败 "实际字段值与预期不符" ;;
                *) record "$label" 阻塞 "$native_reason" ;;
            esac ;;
        release)
            if [[ -z "${TEXTFLASH_E2E_DMG:-}" || -z "${TEXTFLASH_E2E_VERSION:-}" ]]; then
                record "$label" 阻塞 "未提供候选 DMG 和版本"
            elif mise run smoke:release -- "$TEXTFLASH_E2E_DMG" "$TEXTFLASH_E2E_VERSION" > "$scratch/release.log" 2>&1; then
                record "$label" 通过 "隔离签名 DMG 烟测通过"
            else record "$label" 失败 "签名 DMG 烟测失败"; fi ;;
        settings|manage)
            if ensure_desktop; then record_driver "$label" --e2e-desktop "$id" "$target_pid"
            else record "$label" 阻塞 "$desktop_reason"; fi ;;
        wechat|sublime|codex|raycast|pastry|onepassword-quick|onepassword-main|onepassword-notes)
            scenario="${TEXTFLASH_E2E_SCENARIOS:-}/$id.json"
            if ! safe_test_account; then record "$label" 阻塞 "未指定当前账户为独立桌面测试账户"
            elif [[ -z "${TEXTFLASH_E2E_SCENARIOS:-}" || ! -f "$scenario" ]]; then
                record "$label" 阻塞 "缺少此应用的合成场景定位配置"
            elif ensure_desktop; then record_driver "$label" --e2e-scenario "$id" "$scenario"
            else record "$label" 阻塞 "$desktop_reason"; fi ;;
        update)
            if ! safe_test_account; then record "$label" 阻塞 "未指定当前账户为独立桌面测试账户"
            elif [[ -z "${TEXTFLASH_E2E_PREVIOUS_APP:-}" || -z "${TEXTFLASH_E2E_DMG:-}" || -z "${TEXTFLASH_E2E_VERSION:-}" ]]; then
                record "$label" 阻塞 "缺少旧版签名 App、候选 DMG 或版本"
            elif ! ensure_desktop; then record "$label" 阻塞 "$desktop_reason"
            elif run_update > "$scratch/update-driver.log" 2>&1; then record "$label" 通过 "真实安装 helper 替换临时 App，版本验签与重启通过"
            else record "$label" 失败 "隔离升级、版本验签或重启失败"; fi ;;
        *) record "$label" 失败 "案例没有驱动映射" ;;
    esac
done < "$cases"

printf '\n共 %d 项，%d 通过，%d 失败，%d 阻塞。\n' "$((passes + failures + blocks))" "$passes" "$failures" "$blocks" >> "$staged"
cp "$staged" "$report"
source "$root/scripts/lib/e2e_report.sh"
print_e2e_summary "$report"
if (( failures > 0 )); then exit 1; fi
if (( blocks > 0 )); then exit 2; fi
