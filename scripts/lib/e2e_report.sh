# 从报告的结果行生成终端摘要，供本地和隔离运行共用。
print_e2e_summary() {
    local report="$1"
    # 状态是固定的 UTF-8 标记，按字节比较，避免 macOS awk 在某些区域设置下误判。
    LC_ALL=C awk -F '|' '
        NF == 5 {
            label = $2
            status = $3
            detail = $4
            sub(/^ +/, "", label); sub(/ +$/, "", label)
            sub(/^ +/, "", status); sub(/ +$/, "", status)
            sub(/^ +/, "", detail); sub(/ +$/, "", detail)
            gsub(/`/, "", label)
            gsub(/`/, "", detail)
            if (status == "通过") passed++
            if (status == "失败") failures[++failed] = label " — " detail
            if (status == "阻塞") blockers[++blocked] = label " — " detail
        }
        END {
            total = passed + failed + blocked
            if (total == 0) {
                print "E2E 未记录案例结果"
            } else if (failed == 0 && blocked == 0) {
                printf "E2E 全部通过（%d/%d）\n", passed, total
            } else {
                printf "E2E 共 %d 项，%d 通过，%d 失败，%d 阻塞\n", total, passed, failed, blocked
                for (i = 1; i <= failed; i++) printf "  失败  %s\n", failures[i]
                for (i = 1; i <= blocked; i++) printf "  阻塞  %s\n", blockers[i]
            }
        }
    ' "$report"
    printf '报告 %s\n' "$report"
}
