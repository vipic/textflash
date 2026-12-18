import AppKit
import Foundation
import OSLog

// 仅持有不可变配置和线程安全的 URLSession、UserDefaults。
final class UpdateChecker: @unchecked Sendable {
    static let shared = UpdateChecker()
    fileprivate static let maxDownloadBytes: Int64 = 300 * 1024 * 1024
    static let maxUpdateErrorBytes = 2 * 1024

    private let log = Logger(subsystem: "com.nekutai.textflash", category: "update")
    private let session: URLSession
    private let lastCheckKey = "TextFlashLastUpdateCheck"
    private let lastReleaseNotesKey = "TextFlashLastReleaseNotes"
    private let availableUpdateKey = "TextFlashAvailableUpdateTag"
    private let checkInterval: TimeInterval = 86_400
    private let defaults: UserDefaults

    var isDevBuild: Bool {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        return version.contains("-dev") || Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true
    }

    struct ReleaseInfo: Decodable {
        let tag_name: String
        let html_url: String
        let body: String?
        let assets: [Asset]

        struct Asset: Decodable {
            let name: String
            let browser_download_url: String
            let size: Int
        }
    }

    struct UpdateResult {
        let currentVersion: String
        let latestVersion: String
        let releaseNotes: String
        let downloadURL: String
        let downloadSize: Int
        let htmlURL: String
    }

    init(defaults: UserDefaults = .standard, configuration config: URLSessionConfiguration = .ephemeral) {
        self.defaults = defaults
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        session = URLSession(configuration: config)
    }

    func checkForUpdate(force: Bool = false) async throws -> UpdateResult? {
        guard !isDevBuild else {
            log.info("开发版本，跳过更新检查")
            return nil
        }

        let now = Date()
        if !force {
            let lastCheck = defaults.object(forKey: lastCheckKey) as? Date ?? .distantPast
            if now.timeIntervalSince(lastCheck) < checkInterval {
                log.info("距上次检查不足 24 小时，跳过")
                return nil
            }
        }

        guard let release = await fetchLatestRelease() else { throw UpdateError.checkFailed }

        let currentVersion = currentVersionString()
        guard Self.isNewer(tag: release.tag_name, than: currentVersion) else {
            defaults.set(now, forKey: lastCheckKey)
            cacheResult(release)
            defaults.removeObject(forKey: availableUpdateKey)
            return nil
        }

        guard let dmg = release.assets.first(where: { $0.name.hasSuffix(".dmg") }) else {
            log.error("Release 中没有找到 DMG 文件")
            throw UpdateError.checkFailed
        }

        defaults.set(release.tag_name, forKey: availableUpdateKey)
        defaults.set(now, forKey: lastCheckKey)
        return UpdateResult(
            currentVersion: currentVersion,
            latestVersion: Self.displayVersion(release.tag_name),
            releaseNotes: release.body ?? "",
            downloadURL: dmg.browser_download_url,
            downloadSize: dmg.size,
            htmlURL: release.html_url
        )
    }

    var hasAvailableUpdate: Bool {
        guard !isDevBuild, let tag = defaults.string(forKey: availableUpdateKey) else { return false }
        return Self.isNewer(tag: tag, than: currentVersionString())
    }

    func cachedReleaseNotes() -> String? {
        defaults.string(forKey: lastReleaseNotesKey)
    }

    func lastCheckDate() -> Date? {
        defaults.object(forKey: lastCheckKey) as? Date
    }

    func downloadBinary(from urlString: String, expectedSize: Int, onProgress: (@MainActor @Sendable (Double) -> Void)? = nil) async throws -> UpdateWorkspace {
        guard let url = URL(string: urlString) else {
            throw UpdateError.invalidURL
        }
        guard url.scheme?.lowercased() == "https" else {
            throw UpdateError.insecureURL
        }

        let delegate = StreamingDownloadDelegate(expectedSize: expectedSize, onProgress: onProgress)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        return try await withTaskCancellationHandler {
            let workspace = try await delegate.download(from: url, using: session)
            do {
                try await UpdateIntegrity.verifyDownload(workspace.dmg, from: url, size: expectedSize)
                try Task.checkCancellation()
                return workspace
            } catch {
                workspace.discard()
                throw error
            }
        } onCancel: {
            session.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
        }
    }

    @MainActor
    func applyUpdate(in workspace: UpdateWorkspace, expectedVersion: String) throws {
        var handedOff = false
        defer { if !handedOff { workspace.discard() } }
        guard let updateDirectory = Self.updateDiagnosticsDirectory else {
            throw UpdateError.diagnosticsUnavailable
        }
        try PrivateStorage.ensureDirectory(updateDirectory)
        try workspace.writeInstaller()

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
        task.arguments = [
            "/bin/bash",
            workspace.installer.path,
            workspace.dmg.path,
            Bundle.main.bundlePath,
            Self.displayVersion(expectedVersion),
            String(ProcessInfo.processInfo.processIdentifier),
            updateDirectory.path
        ]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        handedOff = true

        NSApp.terminate(nil)
    }

    static func isNewer(tag: String, than current: String) -> Bool {
        let tagParts = displayVersion(tag).split(separator: ".")
        let currentParts = displayVersion(current).split(separator: ".")

        for i in 0..<max(tagParts.count, currentParts.count) {
            let tagValue = i < tagParts.count ? (Int(tagParts[i]) ?? 0) : 0
            let currentValue = i < currentParts.count ? (Int(currentParts[i]) ?? 0) : 0
            if tagValue > currentValue { return true }
            if tagValue < currentValue { return false }
        }
        return false
    }

    static func displayVersion(_ version: String) -> String {
        version.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^v+"#, with: "", options: .regularExpression)
    }

    static var updateDiagnosticsDirectory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("TextFlash", isDirectory: true)
    }

    static var updateErrorReportURL: URL? {
        updateDiagnosticsDirectory?.appendingPathComponent("update_error.txt")
    }

    static func readUpdateErrorReport(at url: URL, maxBytes: Int = maxUpdateErrorBytes) -> String? {
        guard maxBytes > 0,
              let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }

        guard let data = try? handle.read(upToCount: maxBytes),
              let text = String(data: data, encoding: .utf8)
        else { return nil }
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? nil : message
    }

    fileprivate static func downloadProgress(totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64, expectedSize: Int) -> Double? {
        let totalBytes = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : Int64(expectedSize)
        guard totalBytes > 0 else { return nil }
        let progress = Double(totalBytesWritten) / Double(totalBytes)
        return min(max(progress, 0), 0.99)
    }

    private func currentVersionString() -> String {
        AppVersion.displayCurrent
    }

    private func cacheResult(_ result: ReleaseInfo) {
        defaults.set(result.body, forKey: lastReleaseNotesKey)
    }

    private func fetchLatestRelease() async -> ReleaseInfo? {
        guard let url = URL(string: "https://api.github.com/repos/vipic/textflash/releases/latest") else {
            return nil
        }

        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("TextFlash/1.0", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode) else {
                log.error("GitHub API 返回非 200")
                return nil
            }
            return try JSONDecoder().decode(ReleaseInfo.self, from: data)
        } catch {
            log.error("获取 Release 失败: \(error.localizedDescription)")
            return nil
        }
    }

    enum UpdateError: LocalizedError, Equatable {
        case checkFailed
        case invalidURL
        case insecureURL
        case downloadFailed
        case diagnosticsUnavailable

        var errorDescription: String? {
            switch self {
            case .checkFailed: return L10n.t("update.checkFailed")
            case .invalidURL: return L10n.t("update.error.invalidURL")
            case .insecureURL: return L10n.t("update.error.insecureURL")
            case .downloadFailed: return L10n.t("update.error.downloadFailed")
            case .diagnosticsUnavailable: return L10n.t("update.error.diagnosticsUnavailable")
            }
        }
    }
}

struct UpdateWorkspace {
    let directory: URL
    var dmg: URL { directory.appendingPathComponent("update.dmg") }
    var installer: URL { directory.appendingPathComponent("install.sh") }

    init() throws { directory = try PrivateStorage.temporaryDirectory() }

    func writeInstaller() throws {
        let handle = try PrivateStorage.createFile(installer)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data(UpdateInstallScriptBuilder.script().utf8))
        try handle.close()
    }

    func discard() {
        try? FileManager.default.removeItem(at: directory)
    }
}

// 每次下载独占实例，响应和完成回调在 URLSession 的串行代理队列中执行。
private final class StreamingDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let onProgress: (@MainActor @Sendable (Double) -> Void)?
    private let expectedSize: Int
    private var lastProgress = 0.0
    private var totalBytesWritten: Int64 = 0
    private var totalBytesExpectedToWrite: Int64 = 0
    private var continuation: CheckedContinuation<UpdateWorkspace, Error>?
    private var workspace: UpdateWorkspace?
    private var fileHandle: FileHandle?
    private var didReceiveSuccessfulResponse = false
    private var didFinish = false

    init(expectedSize: Int, onProgress: (@MainActor @Sendable (Double) -> Void)?) {
        self.expectedSize = expectedSize
        self.onProgress = onProgress
    }

    func download(from url: URL, using session: URLSession) async throws -> UpdateWorkspace {
        let workspace = try UpdateWorkspace()
        do {
            fileHandle = try PrivateStorage.createFile(workspace.dmg)
        } catch {
            workspace.discard()
            throw error
        }
        self.workspace = workspace

        let task = session.dataTask(with: url)
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            task.resume()
            if Task.isCancelled { task.cancel() }
        }
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            completionHandler(.cancel)
            finish(with: UpdateChecker.UpdateError.downloadFailed)
            return
        }

        if response.expectedContentLength > UpdateChecker.maxDownloadBytes {
            completionHandler(.cancel)
            finish(with: UpdateChecker.UpdateError.downloadFailed)
            return
        }

        didReceiveSuccessfulResponse = true
        totalBytesExpectedToWrite = response.expectedContentLength
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if totalBytesWritten + Int64(data.count) > UpdateChecker.maxDownloadBytes {
            dataTask.cancel()
            finish(with: UpdateChecker.UpdateError.downloadFailed)
            return
        }

        do {
            try fileHandle?.write(contentsOf: data)
        } catch {
            dataTask.cancel()
            finish(with: error)
            return
        }

        totalBytesWritten += Int64(data.count)
        guard let progress = UpdateChecker.downloadProgress(
            totalBytesWritten: totalBytesWritten,
            totalBytesExpectedToWrite: totalBytesExpectedToWrite,
            expectedSize: expectedSize
        ), progress > lastProgress else {
            return
        }

        lastProgress = progress
        DispatchQueue.main.async { [onProgress] in onProgress?(progress) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { session.finishTasksAndInvalidate() }
        if let error {
            finish(with: error)
            return
        }
        guard didReceiveSuccessfulResponse, let workspace else {
            finish(with: UpdateChecker.UpdateError.downloadFailed)
            return
        }
        if expectedSize > 0, totalBytesWritten != Int64(expectedSize) {
            finish(with: UpdateChecker.UpdateError.downloadFailed)
            return
        }

        DispatchQueue.main.async { [onProgress] in onProgress?(1.0) }
        finish(with: workspace)
    }

    private func finish(with workspace: UpdateWorkspace) {
        guard !didFinish else { return }
        didFinish = true
        closeFile()
        continuation?.resume(returning: workspace)
        continuation = nil
    }

    private func finish(with error: Error) {
        guard !didFinish else { return }
        didFinish = true
        closeFile()
        workspace?.discard()
        continuation?.resume(throwing: error)
        continuation = nil
    }

    private func closeFile() {
        try? fileHandle?.close()
        fileHandle = nil
    }
}
