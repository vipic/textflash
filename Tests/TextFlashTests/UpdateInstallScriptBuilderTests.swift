import Foundation
import Testing
@testable import TextFlash

/// 单独执行生成的 helper；用临时文件和命令替身，不挂载镜像、不签名、不启动应用。
@Test(arguments: ["missingArgs", "badVersion", "otherSigner", "rotated", "sameSigner"])
func updateHelperUsesRuntimePathsAndChecksIdentity(_ mode: String) throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("Update's test \(UUID())")
    defer { try? fm.removeItem(at: root) }
    let volume = root.appendingPathComponent("Volumes/Test"), candidate = volume.appendingPathComponent("TextFlash.app")
    let target = root.appendingPathComponent("Old App.app"), update = root.appendingPathComponent("Private Log")
    let helper = root.appendingPathComponent("update.sh"), mocks = root.appendingPathComponent("commands.sh")
    let dmg = root.appendingPathComponent("Test's image.dmg")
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
            [[ ${!#} == "$IMAGE" ]] || return 42
            printf 'fixture\t%s\n' "$TEST_VOLUME"
        else [[ $1 == detach && $2 == "$TEST_VOLUME" ]]; fi
    }
    kill() { [[ $1 == -0 && $2 == 12345 ]] && touch "$ROOT/checked-pid"; return 1; }
    open() { printf '%s' "$1" > "$ROOT/opened"; }
    function /usr/bin/codesign {
        case "$1" in
            --verify|-dv) return 0;;
            -dr) if [[ $MODE == sameSigner || $3 == "$OLD" ]]; then echo 'designated => original'; else echo 'designated => changed'; fi;;
            -dvv) if [[ $MODE == rotated || $2 == "$OLD" ]]; then echo 'Authority=Nekutai'; else echo 'Authority=other'; fi;;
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
    let accepted = ["sameSigner", "rotated"].contains(mode)
    #expect(process.terminationStatus == (accepted ? 0 : 1))
    #expect(fm.fileExists(atPath: root.appendingPathComponent("checked-pid").path))
    #expect(try String(contentsOf: root.appendingPathComponent("opened"), encoding: .utf8) == target.path)
    #expect(try String(contentsOf: target.appendingPathComponent("marker"), encoding: .utf8) == (accepted ? "new" : "old"))
    let errorFile = update.appendingPathComponent("update_error.txt")
    #expect(fm.fileExists(atPath: update.appendingPathComponent("update.log").path))
    if accepted { #expect(!fm.fileExists(atPath: errorFile.path)) }
    else {
        let reason = try String(contentsOf: errorFile, encoding: .utf8)
        #expect(reason.contains(mode == "badVersion" ? "版本" : "签名"))
        let attributes = try fm.attributesOfItem(atPath: errorFile.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }
}
