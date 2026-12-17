import AppKit

/// 只在明确启用粘贴的应用里短暂持有，拒绝不完整或过大的快照。
struct PasteboardBackup {
    private static let marker = NSPasteboard.PasteboardType("com.nekutai.textflash.temporary")
    private let items: [NSPasteboardItem]
    private let generation: Int

    init?(_ board: NSPasteboard) {
        generation = board.changeCount
        guard board.types?.contains(Self.marker) != true, let originals = board.pasteboardItems else { return nil }
        var copies: [NSPasteboardItem] = []
        var remaining = 8 * 1024 * 1024
        for original in originals {
            let copy = NSPasteboardItem()
            guard !original.types.isEmpty else { return nil }
            for type in original.types {
                guard let data = original.data(forType: type), data.count <= remaining,
                      copy.setData(data, forType: type) else { return nil }
                remaining -= data.count
            }
            copies.append(copy)
        }
        guard generation == board.changeCount else { return nil }
        items = copies
    }

    enum Result { case posted, unavailable, restoreFailed }

    @MainActor
    func paste(_ text: String, on board: NSPasteboard, send: () -> Bool,
               onRestoreFailure: @escaping () -> Void) -> Result {
        guard board.changeCount == generation else { return .unavailable }
        let item = NSPasteboardItem()
        let token = UUID().uuidString
        guard item.setString(text, forType: .string), item.setString(token, forType: Self.marker),
              item.setData(Data(), forType: .init("org.nspasteboard.TransientType")) else { return .unavailable }
        let cleared = board.clearContents()
        guard board.changeCount == cleared else { return .unavailable }
        guard board.writeObjects([item]) else {
            return restore(board, expected: cleared) ? .unavailable : .restoreFailed
        }
        let owned = board.changeCount
        guard board.string(forType: Self.marker) == token, board.changeCount == owned else { return .unavailable }
        guard send() else {
            return restore(board, expected: owned) ? .unavailable : .restoreFailed
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(300)) {
            if !restore(board, expected: owned) { onRestoreFailure() }
        }
        return .posted
    }

    private func restore(_ board: NSPasteboard, expected: Int) -> Bool {
        guard board.changeCount == expected else { return true }
        board.clearContents()
        return items.isEmpty || board.writeObjects(items)
    }
}
