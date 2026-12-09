import Foundation
import Darwin

/// 仅供应用自己管理的目录和文件，不改变用户手动导出的文档权限。
enum PrivateStorage {
    static func ensureDirectory(_ url: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try files.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeDirectory else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    static func ensureFile(_ url: URL, createIfMissing: Bool = false) throws {
        let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | (createIfMissing ? O_CREAT : 0)
        let fd = Darwin.open(url.path, flags, 0o600)
        guard fd >= 0 else {
            if errno == ENOENT, !createIfMissing { return }
            throw posixError()
        }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        guard fchmod(fd, 0o600) == 0 else { throw posixError() }
    }

    static func createFile(_ url: URL) throws -> FileHandle {
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw posixError() }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    static func temporaryDirectory() throws -> URL {
        let template = FileManager.default.temporaryDirectory.appendingPathComponent("textflash-update.XXXXXX").path
        var buffer = Array(template.utf8CString)
        return try buffer.withUnsafeMutableBufferPointer { path in
            guard let base = path.baseAddress, mkdtemp(base) != nil else { throw posixError() }
            return URL(fileURLWithPath: String(cString: base), isDirectory: true)
        }
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
