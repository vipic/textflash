# deploy/release 共用的稳定签名约定；失败不得重试为 ad-hoc。
stable_signing_identity() {
    local identity="${CODESIGN_IDENTITY:-Nekutai}"
    if [[ "$identity" == - ]]; then
        echo '必须使用稳定代码签名身份，不能使用 ad-hoc 签名。' >&2
        return 1
    fi
    printf '%s\n' "$identity"
}

sign_app() {
    local identity
    identity="$(stable_signing_identity)" || return 1
    codesign --force --deep --sign "$identity" "$1"
}
