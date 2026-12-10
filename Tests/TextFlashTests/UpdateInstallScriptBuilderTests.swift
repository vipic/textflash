import Foundation
import Testing
@testable import TextFlash

/// 单独执行生成的 helper；用临时文件和命令替身，不挂载镜像、不签名、不启动应用。
@Test(arguments: ["missingArgs", "processAlive", "badVersion", "otherSigner", "rotated", "missingCurrent", "missingCandidate", "readFailure", "requirementRejected", "sameSigner"])
func updateHelperUsesRuntimePathsAndChecksIdentity(_ mode: String) throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("Update's test \(UUID())")
    defer { try? fm.removeItem(at: root) }
    let volume = root.appendingPathComponent("Volumes/Test"), candidate = volume.appendingPathComponent("TextFlash.app")
    let target = root.appendingPathComponent("Old App.app"), update = root.appendingPathComponent("Private Log")
    let workspace = root.appendingPathComponent("Private Attempt")
    let helper = workspace.appendingPathComponent("update.sh"), mocks = root.appendingPathComponent("commands.sh")
    let dmg = workspace.appendingPathComponent("Test's image.dmg")
    try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
    try fm.createDirectory(at: candidate.appendingPathComponent("Contents"), withIntermediateDirectories: true)
    try fm.createDirectory(at: target, withIntermediateDirectories: true)
    let plist = ["CFBundleIdentifier": "com.nekutai.textflash", "CFBundleShortVersionString": "1.2.3"]
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        .write(to: candidate.appendingPathComponent("Contents/Info.plist"))
    try Data("old".utf8).write(to: target.appendingPathComponent("marker"))
    try Data("new".utf8).write(to: candidate.appendingPathComponent("marker"))
    try Data().write(to: dmg)
    try UpdateInstallScriptBuilder.script().write(to: helper, atomically: false, encoding: .utf8)
    try #"""
    hdiutil() {
        if [[ $1 == attach ]]; then
            touch "$ROOT/mount-attempted"
            [[ ${!#} == "$IMAGE" ]] || return 42
            printf 'fixture\t%s\n' "$TEST_VOLUME"
        else [[ $1 == detach && $2 == "$TEST_VOLUME" ]]; fi
    }
    kill() {
        [[ $1 == -0 && $2 == 12345 ]] || return 2
        touch "$ROOT/checked-pid"
        [[ $MODE == processAlive ]]
    }
    sleep() { :; }
    open() { printf '%s' "$1" > "$ROOT/opened"; }
    function /usr/bin/codesign {
        case "$1" in
            --verify)
                if [[ $3 == --test-requirement=* ]]; then
                    [[ $3 == '--test-requirement==identifier "com.nekutai.textflash" and certificate leaf = H"abcd"' && $MODE != requirementRejected ]]
                else [[ $2 == --deep ]]; fi;;
            -dv) return 0;;
            -dr)
                if [[ $MODE == missingCurrent && $3 == "$OLD" || $MODE == missingCandidate && $3 != "$OLD" ]]; then return 0; fi
                if [[ $3 == "$OLD" || $MODE == sameSigner || $MODE == requirementRejected || $MODE == readFailure ]]; then
                    echo 'designated => identifier "com.nekutai.textflash" and certificate leaf = H"abcd"'
                else
                    echo 'designated => identifier "com.nekutai.textflash" and certificate leaf = H"ef12"'
                fi
                [[ $MODE != readFailure ]];;
            -dvv) echo 'Authority=Nekutai';;
            *) return 2;;
        esac
    }
    """#.write(to: mocks, atomically: false, encoding: .utf8)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/bash")
    process.currentDirectoryURL = root
    process.arguments = [helper.path] + (mode == "missingArgs" ? [] : [dmg.path, target.path, mode == "badVersion" ? "2.0.0" : "1.2.3", "12345", update.path])
    process.environment = ["BASH_ENV": mocks.path, "PATH": "/usr/bin:/bin", "ROOT": root.path,
        "HOME": root.path, "TEST_VOLUME": volume.path, "MODE": mode, "OLD": target.path, "IMAGE": dmg.path]
    try process.run(); process.waitUntilExit()
    if mode == "missingArgs" {
        #expect(process.terminationStatus == 2)
        #expect(!fm.fileExists(atPath: update.path))
        return
    }
    let accepted = mode == "sameSigner"
    #expect(process.terminationStatus == (accepted ? 0 : 1))
    #expect(fm.fileExists(atPath: root.appendingPathComponent("checked-pid").path))
    if mode == "processAlive" {
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("opened").path))
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("mount-attempted").path))
    } else {
        #expect(try String(contentsOf: root.appendingPathComponent("opened"), encoding: .utf8) == target.path)
    }
    #expect(!fm.fileExists(atPath: workspace.path))
    #expect(try String(contentsOf: target.appendingPathComponent("marker"), encoding: .utf8) == (accepted ? "new" : "old"))
    let errorFile = update.appendingPathComponent("update_error.txt")
    #expect(fm.fileExists(atPath: update.appendingPathComponent("update.log").path))
    if accepted { #expect(!fm.fileExists(atPath: errorFile.path)) }
    else {
        let reason = try String(contentsOf: errorFile, encoding: .utf8)
        let reasonText = mode == "processAlive" ? "旧进程" : (mode == "badVersion" ? "版本" : "签名")
        #expect(reason.contains(reasonText))
        if mode == "requirementRejected" {
            #expect(reason.contains("无法按当前 App 的签名要求验证更新包"))
        }
        if mode == "otherSigner" || mode == "rotated" {
            #expect(reason.contains("签名身份与当前 App 不匹配"))
        }
        let attributes = try fm.attributesOfItem(atPath: errorFile.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }
}
