import Foundation
import Testing
@testable import TextFlash

private final class OfflineProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}

private final class AvailableUpdateProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let json = """
            {"tag_name":"v999.0.0","html_url":"https://example.invalid/release",
             "assets":[{"name":"TextFlash.dmg","browser_download_url":"https://example.invalid/app.dmg","size":10}]}
            """
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Test func availableUpdateRemainsVisibleDuringStartupCheckCooldown() async throws {
    let suite = "TextFlashTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [AvailableUpdateProtocol.self]
    let checker = UpdateChecker(defaults: defaults, configuration: configuration)
    #expect(!checker.hasAvailableUpdate)
    let update = try await checker.checkForUpdate()
    #expect(update != nil)

    let restarted = UpdateChecker(defaults: defaults, configuration: configuration)
    #expect(try await restarted.checkForUpdate() == nil)
    #expect(restarted.hasAvailableUpdate)
}

@Test func updateAttemptsUseSeparatePrivateWorkspaces() throws {
    let first = try UpdateWorkspace()
    defer { first.discard() }
    let second = try UpdateWorkspace()
    defer { second.discard() }
    #expect(first.directory != second.directory)
    let handle = try PrivateStorage.createFile(first.dmg)
    try handle.close()
    try first.writeInstaller()
    let files = FileManager.default
    #expect(try files.attributesOfItem(atPath: first.directory.path)[.posixPermissions] as? Int == 0o700)
    for url in [first.dmg, first.installer] {
        #expect(try files.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
    }
    first.discard()
    #expect(!files.fileExists(atPath: first.directory.path))
    #expect(files.fileExists(atPath: second.directory.path))
}

@Test func startupCheckRespectsIntervalButManualCheckReportsOffline() async throws {
    let suite = "TextFlashTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [OfflineProtocol.self]
    let checker = UpdateChecker(defaults: defaults, configuration: config)
    defaults.set(Date(), forKey: "TextFlashLastUpdateCheck")
    let skipped = try await checker.checkForUpdate()
    #expect(skipped == nil)
    await #expect(throws: UpdateChecker.UpdateError.checkFailed) { try await checker.checkForUpdate(force: true) }
    let expired = Date(timeIntervalSince1970: 100)
    defaults.set(expired, forKey: "TextFlashLastUpdateCheck")
    await #expect(throws: UpdateChecker.UpdateError.checkFailed) { try await checker.checkForUpdate() }
    #expect(checker.lastCheckDate() == expired)
}
