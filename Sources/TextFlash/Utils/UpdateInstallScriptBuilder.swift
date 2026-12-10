import Foundation

enum UpdateInstallScriptBuilder {
    static func script() -> String {
        """
        #!/bin/bash
        set -e
        if [ "$#" -ne 5 ]; then
            echo "Usage: $0 dmg-path target-app expected-version current-pid update-directory" >&2
            exit 2
        fi

        DMG="$1"
        TARGET="$2"
        EXPECTED_VERSION="$3"
        CURRENT_PID="$4"
        UPDATE_DIR="$5"
        LOG="$UPDATE_DIR/update.log"
        ERROR_FILE="$UPDATE_DIR/update_error.txt"
        umask 077
        cleanup() {
            if [ -n "${VOLUME:-}" ] && [ -d "$VOLUME" ]; then
                hdiutil detach "$VOLUME" -quiet || true
            fi
            rm -f -- "$DMG" "$0" || true
            rmdir -- "$(dirname "$DMG")" 2>/dev/null || true
        }
        trap cleanup EXIT
        mkdir -p "$UPDATE_DIR"
        rm -f "$LOG"
        exec >> "$LOG" 2>&1
        echo "TextFlash update started at $(date)"
        echo "Expected version: $EXPECTED_VERSION"
        TARGET_PARENT=$(dirname "$TARGET")
        TARGET_NAME=$(basename "$TARGET")
        echo "Target app: $TARGET_NAME"
        BACKUP="$TARGET_PARENT/.${TARGET_NAME}.update-backup-$(date +%s)"
        rm -f "$ERROR_FILE"

        fail_update() {
            echo "❌ $1" >&2
            printf "%s\\n" "$1" > "$ERROR_FILE"
            if [ "${2:-}" != no-relaunch ]; then open "$TARGET"; fi
            exit 1
        }

        echo "Waiting for current process to exit: $CURRENT_PID"
        for _ in $(seq 1 100); do
            if ! kill -0 "$CURRENT_PID" 2>/dev/null; then break; fi
            sleep 0.1
        done
        if kill -0 "$CURRENT_PID" 2>/dev/null; then
            fail_update "旧进程未在预期时间内退出，已取消安装" no-relaunch
        fi

        echo "Mounting DMG..."
        if ! MOUNT_OUTPUT=$(hdiutil attach -noverify -noautoopen -nobrowse "$DMG" 2>&1); then
            fail_update "DMG 挂载失败"
        fi
        VOLUME=$(echo "$MOUNT_OUTPUT" | grep '/Volumes/' | tail -1 | awk -F'\\t' '{print $NF}')

        if [ ! -d "$VOLUME/TextFlash.app" ]; then
            fail_update "DMG 挂载失败或缺少 TextFlash.app"
        fi

        CANDIDATE="$VOLUME/TextFlash.app"
        CANDIDATE_BUNDLE=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$CANDIDATE/Contents/Info.plist" 2>/dev/null || true)
        CANDIDATE_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$CANDIDATE/Contents/Info.plist" 2>/dev/null || true)
        if [ "$CANDIDATE_BUNDLE" != "com.nekutai.textflash" ]; then
            fail_update "更新包 Bundle ID 不匹配: $CANDIDATE_BUNDLE"
        fi
        if [ "$CANDIDATE_VERSION" != "$EXPECTED_VERSION" ]; then
            fail_update "更新包版本不匹配: $CANDIDATE_VERSION，期望 $EXPECTED_VERSION"
        fi

        if ! /usr/bin/codesign --verify --deep --strict "$CANDIDATE" 2>/dev/null; then
            fail_update "更新包签名校验失败"
        fi
        if ! CANDIDATE_SIGNATURE=$(/usr/bin/codesign -dv "$CANDIDATE" 2>&1); then
            fail_update "无法读取更新包签名"
        fi
        if echo "$CANDIDATE_SIGNATURE" | grep -q "Signature=adhoc"; then
            fail_update "更新包使用 ad-hoc 签名，拒绝自动更新"
        fi

        read_requirement() {
            local output requirement
            output=$(/usr/bin/codesign -dr - "$1" 2>&1) || return 1
            requirement=$(printf '%s\\n' "$output" | sed -n 's/^designated => //p')
            [[ "$requirement" == *[![:space:]]* && "$requirement" != *$'\\n'* ]] || return 1
            printf '%s' "$requirement"
        }

        if ! CURRENT_REQ=$(read_requirement "$TARGET"); then
            fail_update "无法读取当前 App 的签名要求，拒绝自动更新"
        fi
        if ! CANDIDATE_REQ=$(read_requirement "$CANDIDATE"); then
            fail_update "无法读取更新包的签名要求，拒绝自动更新"
        fi
        if [ "$CANDIDATE_REQ" != "$CURRENT_REQ" ]; then
            fail_update "更新包签名身份与当前 App 不匹配，拒绝自动更新。请手动下载：https://github.com/vipic/textflash/releases/latest"
        fi
        # codesign 要求内联的签名条件以等号开头，否则会当作文件路径读取。
        if ! /usr/bin/codesign --verify --strict --test-requirement="=$CURRENT_REQ" "$CANDIDATE" 2>/dev/null; then
            fail_update "无法按当前 App 的签名要求验证更新包，已取消安装。请手动下载：https://github.com/vipic/textflash/releases/latest"
        fi

        if kill -0 "$CURRENT_PID" 2>/dev/null; then
            fail_update "旧进程仍在运行，已取消安装" no-relaunch
        fi
        echo "Replacing app..."
        mv "$TARGET" "$BACKUP"
        if ! cp -R "$CANDIDATE" "$TARGET"; then
            rm -rf "$TARGET"
            mv "$BACKUP" "$TARGET"
            fail_update "更新包复制失败，已恢复旧版本"
        fi

        INSTALLED_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$TARGET/Contents/Info.plist" 2>/dev/null || true)
        if [ "$INSTALLED_VERSION" != "$EXPECTED_VERSION" ]; then
            rm -rf "$TARGET"
            mv "$BACKUP" "$TARGET"
            fail_update "安装后版本仍为 $INSTALLED_VERSION，期望 $EXPECTED_VERSION，已恢复旧版本"
        fi
        rm -rf "$BACKUP"

        echo "Detaching DMG..."
        hdiutil detach "$VOLUME" -quiet
        VOLUME=
        echo "Launching updated app..."
        open "$TARGET"
        echo "TextFlash update finished at $(date)"
        """
    }
}
