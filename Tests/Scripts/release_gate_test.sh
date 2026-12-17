#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT
mkdir -p "$TEST_ROOT/repo/scripts/lib" "$TEST_ROOT/bin"
cp "$ROOT/release.sh" "$TEST_ROOT/repo/release.sh"
cp "$ROOT/scripts/lib/"{command_log,signing}.sh "$TEST_ROOT/repo/scripts/lib/"

# 仅调用签名适配函数，记录参数，不访问钥匙串。
(
    source "$ROOT/scripts/lib/signing.sh"
    unset CODESIGN_IDENTITY
    calls=0
    codesign() {
        calls=$((calls + 1))
        [[ $# == 5 && $1 == --force && $2 == --deep && $3 == --sign && $4 == "$expected" && $5 == 'Test App' ]] || exit 2
        return "$status"
    }
    expected=Nekutai status=0
    sign_app 'Test App'
    expected='Other Identity' status=41
    CODESIGN_IDENTITY="$expected" sign_app 'Test App' && exit 3
    [[ $? == 41 && $calls == 2 ]]
    CODESIGN_IDENTITY=- sign_app 'Test App' 2>/dev/null && exit 4
    [[ $calls == 2 ]]
)
unset CODESIGN_IDENTITY

make_stub() {
    local name="$1"
    shift
    printf '#!/bin/bash\n%s\n' "$*" > "$TEST_ROOT/bin/$name"
    chmod +x "$TEST_ROOT/bin/$name"
}

make_stub git 'printf "git %s\n" "$*" >> "$COMMAND_LOG"; case "$1 $2" in "rev-parse HEAD") echo abc;; "rev-parse --is-shallow-repository") echo false;; "rev-list --count") echo 1;; "status --porcelain") :;; "rev-parse --verify") exit 1;; "branch --show-current") echo main;; "remote get-url") :;; "ls-remote origin") :;; esac'
make_stub gh 'printf "gh %s\n" "$*" >> "$COMMAND_LOG"; if [ "$1 $2" = "repo view" ]; then echo owner/repo; elif [[ "$1 $2" == "release view" && "$*" != *"--json url"* ]]; then exit 1; fi'
make_stub security 'echo "  1) ABC \"Nekutai\""'
make_stub mise 'printf "mise %s\n" "$*" >> "$COMMAND_LOG"; exit 42'

export COMMAND_LOG="$TEST_ROOT/commands.log"
if PATH="$TEST_ROOT/bin:$PATH" "$TEST_ROOT/repo/release.sh" 9.9.9 >/dev/null 2>&1; then
    echo "release unexpectedly succeeded after failed validation" >&2
    exit 1
fi
grep -q '^mise run check$' "$COMMAND_LOG"
cp "$ROOT/scripts/artifact.py" "$TEST_ROOT/repo/scripts/"
if PATH="$TEST_ROOT/bin:$PATH" "$TEST_ROOT/repo/release.sh" 9.9.9 --publish >/dev/null 2>&1; then exit 1; fi
[[ $(grep -c '^mise run check$' "$COMMAND_LOG") == 1 ]] || exit 1
if grep -q '^git push' "$COMMAND_LOG" || grep -q '^gh release create' "$COMMAND_LOG"; then
    echo "publishing command ran after failed validation" >&2
    exit 1
fi
# 模拟已验收制品。mise 始终失败，因此成功发布必须完全绕开构建路径。
export PATH="$TEST_ROOT/bin:$PATH"
cd "$TEST_ROOT/repo"
mkdir -p dist/v9.9.9
image=dist/v9.9.9/TextFlash-9.9.9.dmg
printf accepted > "$image"
python3 scripts/artifact.py record "$image" 9.9.9 abc Nekutai "$(python3 scripts/artifact.py sha "$image")"
printf '#!/bin/bash\necho notes\n' > scripts/generate_release_notes.sh
chmod +x scripts/generate_release_notes.sh
printf changed > "$image"
if ./release.sh 9.9.9 --publish >/dev/null 2>&1; then exit 1; fi
if grep -Eq '^(git push|gh release create)' "$COMMAND_LOG"; then exit 1; fi
printf accepted > "$image"
./release.sh 9.9.9 --publish >/dev/null
grep -q '^gh release create v9.9.9 .*TextFlash-9.9.9.dmg .*TextFlash-9.9.9.dmg.sha256' "$COMMAND_LOG"
[[ $(grep -c '^mise run check$' "$COMMAND_LOG") == 1 ]]
echo "release gate behavior test passed"
