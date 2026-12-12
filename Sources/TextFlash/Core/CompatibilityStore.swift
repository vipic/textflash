import Foundation

/// 仅在本次运行内为有问题的控件暂时避开 AX，不修改用户的兼容列表。
struct CompatibilityStore {
    struct Key: Hashable {
        let bundleID: String
        let version: String
        let role: String
        let subrole: String
        let web: Bool
    }

    private var retryAfter: [Key: TimeInterval] = [:]

    mutating func avoidAX(_ key: Key, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        retryAfter = retryAfter.filter { $0.value > now }
        if retryAfter.count >= 128, let oldest = retryAfter.min(by: { $0.value < $1.value }) {
            retryAfter.removeValue(forKey: oldest.key)
        }
        retryAfter[key] = now + 1800
    }

    func prefersUnicode(_ key: Key, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard let expiry = retryAfter[key] else { return false }
        return now < expiry
    }
}
