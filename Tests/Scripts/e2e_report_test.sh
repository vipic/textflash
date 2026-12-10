#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
source "$root/scripts/lib/e2e_report.sh"

assert_output() {
    local expected="$1" actual report locale
    report="$(cat)"
    for locale in C en_US.UTF-8; do
        actual="$(LC_ALL="$locale" print_e2e_summary /dev/stdin <<< "$report")"
        if [[ "$actual" != "$expected" ]]; then
            printf 'E2E 终端摘要与预期不符（%s）。\n预期：\n%s\n实际：\n%s\n' "$locale" "$expected" "$actual" >&2
            exit 1
        fi
    done
}

# 只统计结果行。表头、分隔符与 Markdown 报告里的汇总行不再计数。
{
    printf '# TextFlash E2E 报告\n\n| 案例 | 结果 | 说明 |\n| --- | --- | --- |\n'
    for index in {1..19}; do
        printf '| `case-%s` 合成案例 | 通过 | 断言通过 |\n' "$index"
    done
    printf '\n共 19 项，19 通过，0 失败，0 阻塞。\n'
} | assert_output $'E2E 全部通过（19/19）\n报告 /dev/stdin'

assert_output $'E2E 共 3 项，1 通过，1 失败，1 阻塞\n  失败  settings 设置搜索 — 字段结果不符\n  阻塞  fixture-panel 浮窗 — 观察窗口未就绪\n报告 /dev/stdin' <<'REPORT'
# TextFlash E2E 报告

| 案例 | 结果 | 说明 |
| --- | --- | --- |
| `native` 原生框 | 通过 | 展开完成 |
| `fixture-panel` 浮窗 | 阻塞 | 观察窗口未就绪 |
| `settings` 设置搜索 | 失败 | 字段结果不符 |

共 3 项，1 通过，1 失败，1 阻塞。
REPORT

assert_output $'E2E 未记录案例结果\n报告 /dev/stdin' <<'REPORT'
# TextFlash E2E 报告

| 案例 | 结果 | 说明 |
| --- | --- | --- |
REPORT

printf 'E2E 终端摘要检查通过。\n'
