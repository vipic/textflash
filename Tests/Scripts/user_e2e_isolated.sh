#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"

# 校验受版本控制的文件和未忽略的新文件，覆盖尚未提交的改动。
workspace_digest() {
    git ls-files -z --cached --others --exclude-standard |
        while IFS= read -r -d '' file; do
            if [[ -e "$file" ]]; then
                shasum -a 256 < "$file" | awk -v path="$file" '{print $1, path}'
            else
                printf 'deleted %s\n' "$file"
            fi
        done | LC_ALL=C sort -u | shasum -a 256 | awk '{print $1}'
}

machine_digest() {
    local uuid
    uuid="$(ioreg -rd1 -c IOPlatformExpertDevice | awk -F '"' '/"IOPlatformUUID"/ { print $4; exit }')"
    [[ -n "$uuid" ]] || return 2
    printf '%s' "$uuid" | shasum -a 256 | awk '{print $1}'
}

blocked() { printf '隔离 E2E 未运行：%s\n' "$1" >&2; exit 2; }

run_in_gui() {
    local mise_path="$1" state="$2" status=0
    export TEXTFLASH_E2E_REPORT="$state/report.md"
    "$mise_path" run e2e -- --desktop >&2 || status=$?
    printf '%s\n' "$status" > "$state/status.tmp"
    mv "$state/status.tmp" "$state/status"
}

run_worker() {
    local origin_machine="$1" expected_workspace="$2" uid console_uid mise_path worker_machine actual_workspace
    [[ "$(uname -s)" == Darwin ]] || blocked "测试机必须运行 macOS"
    [[ "$origin_machine" =~ ^[0-9a-f]{64}$ && "$expected_workspace" =~ ^[0-9a-f]{64}$ ]] ||
        blocked "发起端未提供有效的机器和工作区摘要"
    worker_machine="$(machine_digest)" || blocked "无法验证测试机身份"
    [[ "$worker_machine" != "$origin_machine" ]] || blocked "拒绝在发起测试的 Mac 上启动桌面测试"
    actual_workspace="$(workspace_digest)" || blocked "无法读取测试机工作区"
    [[ "$actual_workspace" == "$expected_workspace" ]] || blocked "测试机代码与当前工作区不一致"
    uid="$(id -u)"
    console_uid="$(stat -f '%u' /dev/console)"
    [[ "$console_uid" == "$uid" ]] && launchctl print "gui/$uid" >/dev/null 2>&1 ||
        blocked "SSH 用户没有已登录的图形会话"
    mise_path="$(command -v mise)" || blocked "测试机没有安装 mise"

    # 使用固定标签防止并行运行抢占同一个测试桌面的焦点。
    worker_label="com.nekutai.textflash.e2e-worker"
    worker_domain="gui/$uid"
    worker_state="$(mktemp -d /tmp/textflash-isolated-e2e.XXXXXXXX)"
    worker_loaded=false
    trap cleanup_worker EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    local plist="$worker_state/job.plist"
    plutil -create xml1 "$plist"
    plutil -insert Label -string "$worker_label" "$plist"
    plutil -insert RunAtLoad -bool YES "$plist"
    plutil -insert StandardOutPath -string "$worker_state/output" "$plist"
    plutil -insert StandardErrorPath -string "$worker_state/output" "$plist"
    plutil -insert ProgramArguments -json '[]' "$plist"
    local index=0 argument
    for argument in /bin/bash "$root/Tests/Scripts/user_e2e_isolated.sh" --gui "$mise_path" "$worker_state"; do
        plutil -insert "ProgramArguments.$index" -string "$argument" "$plist"
        index=$((index + 1))
    done
    launchctl bootstrap "$worker_domain" "$plist" || blocked "无法启动图形任务，检查会话或已有测试"
    worker_loaded=true
    local tick status
    for ((tick=0; tick<900; tick++)); do
        if [[ -f "$worker_state/status" ]]; then
            status="$(cat "$worker_state/status")"
            [[ -s "$worker_state/report.md" ]] || blocked "测试机没有生成报告"
            cat "$worker_state/report.md"
            return "$status"
        fi
        sleep 1
    done
    blocked "图形任务在 15 分钟内未完成"
}

cleanup_worker() {
    if "$worker_loaded"; then
        launchctl bootout "$worker_domain/$worker_label" >/dev/null 2>&1 || true
    fi
    rm -rf -- "$worker_state"
}

case "${1:-}" in
    --gui) [[ $# == 3 ]]; run_in_gui "$2" "$3"; exit ;;
    --worker) [[ $# == 3 ]]; run_worker "$2" "$3"; exit ;;
    "") ;;
    *) blocked "只接受 mise run e2e:isolated，无须附加参数" ;;
esac

host="${TEXTFLASH_E2E_SSH_HOST:-}"
checkout="${TEXTFLASH_E2E_REMOTE_ROOT:-}"
[[ "$host" =~ ^[A-Za-z0-9_][A-Za-z0-9_.@-]*$ ]] || blocked "尚未配置 TEXTFLASH_E2E_SSH_HOST"
[[ "$checkout" =~ ^/[A-Za-z0-9_./-]+$ ]] || blocked "TEXTFLASH_E2E_REMOTE_ROOT 必须是无空格的绝对路径"
[[ "$(uname -s)" == Darwin ]] || blocked "发起端必须运行 macOS"
machine="$(machine_digest)" || blocked "无法验证测试机与当前 Mac 的隔离"
digest="$(workspace_digest)" || blocked "无法读取当前工作区"

report="${TEXTFLASH_E2E_REPORT:-$root/.local/e2e-isolated-report.md}"
staged="$(mktemp /tmp/textflash-isolated-report.XXXXXXXX)"
trap 'rm -f -- "$staged"' EXIT
status=0
ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=10 -o ForwardAgent=no -o ClearAllForwardings=yes "$host" \
    "cd '$checkout' && /bin/bash Tests/Scripts/user_e2e_isolated.sh --worker '$machine' '$digest'" > "$staged" || status=$?
if [[ "$(head -1 "$staged")" == '# TextFlash E2E 报告' ]]; then
    mkdir -p "$(dirname "$report")"
    cp "$staged" "$report"
    source "$root/scripts/lib/e2e_report.sh"
    print_e2e_summary "$report"
elif [[ "$status" == 0 ]]; then
    blocked "测试机返回的结果不是 E2E 报告"
fi
exit "$status"
