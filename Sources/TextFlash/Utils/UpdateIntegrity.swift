import CryptoKit
import Foundation

/// 所有正式制品均有同名 .sha256；只比较摘要，不执行来自校验文件的路径。
enum UpdateIntegrity {
    static func verifyDownload(_ file: URL, from url: URL, size: Int) async throws {
        guard url.host == "github.com", url.path.hasPrefix("/vipic/textflash/releases/download/"),
              url.pathExtension == "dmg" else { throw URLError(.badURL) }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: url.appendingPathExtension("sha256"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        var checksum = Data()
        for try await byte in bytes {
            guard checksum.count < 512 else { throw URLError(.dataLengthExceedsMaximum) }
            checksum.append(byte)
        }
        try await verify(file, size: size, name: url.lastPathComponent, checksum: checksum)
    }

    static func verify(_ url: URL, size: Int, name: String, checksum: Data) async throws {
        try await Task.detached(priority: .utility) {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var hash = SHA256(), count = 0
            while let chunk = try file.read(upToCount: 1_048_576), !chunk.isEmpty {
                count += chunk.count
                guard count <= size else { throw CocoaError(.fileReadCorruptFile) }
                hash.update(data: chunk)
            }
            let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
            guard count == size, checksum == Data("\(digest)  \(name)\n".utf8) else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }.value
    }
}
