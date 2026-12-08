import Foundation
import Testing
@testable import TextFlash

struct AppResourceBundleTests {
    @Test func packagedAppCandidatesPreferContentsResources() {
        let appURL = URL(fileURLWithPath: "/Applications/TextFlash.app")
        let resourcesURL = appURL.appendingPathComponent("Contents/Resources")
        let candidates = AppResourceBundle.candidateURLs(bundleURL: appURL, resourceURL: resourcesURL)

        #expect(candidates.first == resourcesURL.appendingPathComponent(AppResourceBundle.bundleName))
        #expect(candidates.contains(appURL.appendingPathComponent(AppResourceBundle.bundleName)))
        #expect(candidates.allSatisfy { !$0.path.contains("/Documents/") })
        #expect(candidates.allSatisfy { !$0.path.contains("/.build/") })
    }

    @Test func missingResourceURLStillHasSafeFallbacks() {
        let appURL = URL(fileURLWithPath: "/Applications/TextFlash.app")
        let candidates = AppResourceBundle.candidateURLs(bundleURL: appURL, resourceURL: nil)

        #expect(candidates.first == appURL.appendingPathComponent("Contents/Resources/\(AppResourceBundle.bundleName)"))
        #expect(candidates.contains(appURL.appendingPathComponent(AppResourceBundle.bundleName)))
        #expect(candidates.allSatisfy { !$0.path.contains("/Documents/") })
    }
}
