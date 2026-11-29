import Foundation
import Testing
@testable import TextFlash

private final class OfflineProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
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
