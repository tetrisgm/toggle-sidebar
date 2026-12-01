import Cocoa
import CryptoKit
import SQLite3

// A row appearing or scrolling under a stationary pointer is not a scrub.
struct TabScrub {
    private var anchorY: CGFloat?
    private var previousRow: Int?

    mutating func moved(to y: CGFloat, row: Int?) -> Bool {
        guard let anchorY else {
            self.anchorY = y
            previousRow = row
            return false
        }
        guard abs(y - anchorY) >= 4 else { return false }
        self.anchorY = y
        guard let row, row != previousRow else { return false }
        previousRow = row
        return true
    }
}

@MainActor final class TabPreview: NSStackView {
    func show(in canvas: NSView, windowID: CGWindowID, expanded: Bool = false) {
        let script = NSAppleScript(source: "tell application id \"com.apple.Safari\" to tell window id \(windowID) to get {URL of every tab, name of every tab}")
        var error: NSDictionary?
        guard let result = script?.executeAndReturnError(&error), error == nil, let urls = result.atIndex(1), urls.numberOfItems > 0 else { return }
        let titles = result.atIndex(2)
        arrangedSubviews.forEach { $0.removeFromSuperview() }
        orientation = .vertical
        spacing = 4
        edgeInsets = NSEdgeInsets(top: 6, left: 5, bottom: 6, right: 5)
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.95).cgColor
        layer?.cornerRadius = 8
        let cache = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Safari/Favicon Cache")
        var db: OpaquePointer?
        sqlite3_open_v2(cache.appendingPathComponent("favicons.db").path, &db, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(db) }
        var query: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT uuid FROM page_url WHERE url = ?", -1, &query, nil)
        defer { sqlite3_finalize(query) }

        let capacity = max(1, Int((canvas.bounds.height - 20) / 28))
        let first = expanded ? 1 : max(1, urls.numberOfItems - capacity + 1)
        for i in first...urls.numberOfItems {
            let url = urls.atIndex(i)?.stringValue ?? ""
            var icon: NSImage?
            if let query {
                sqlite3_reset(query)
                _ = url.withCString { sqlite3_bind_text(query, 1, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
                if sqlite3_step(query) == SQLITE_ROW, let value = sqlite3_column_text(query, 0) {
                    let uuid = String(cString: value)
                    let name = Insecure.MD5.hash(data: Data(uuid.utf8)).map { String(format: "%02X", $0) }.joined()
                    icon = NSImage(contentsOf: cache.appendingPathComponent("favicons").appendingPathComponent(name))
                }
            }
            let button = NSButton(image: icon ?? NSImage(systemSymbolName: "globe", accessibilityDescription: "Tab")!, target: self, action: #selector(selectTab(_:)))
            if expanded {
                button.title = titles?.atIndex(i)?.stringValue ?? url
                button.imagePosition = .imageLeading
                button.alignment = .left
                button.cell?.lineBreakMode = .byTruncatingTail
            }
            button.tag = i
            button.isBordered = false
            button.imageScaling = .scaleProportionallyDown
            button.toolTip = URL(string: url)?.host
            addArrangedSubview(button)
            button.widthAnchor.constraint(equalToConstant: expanded ? 230 : 24).isActive = true
            button.heightAnchor.constraint(equalToConstant: 24).isActive = true
        }
        pinnedID = windowID
        if superview == nil {
            canvas.addSubview(self)
            translatesAutoresizingMaskIntoConstraints = false
            leadingAnchor.constraint(equalTo: canvas.leadingAnchor).isActive = true
            topAnchor.constraint(equalTo: canvas.topAnchor, constant: 4).isActive = true
        }
    }

    private var scrub = TabScrub()
    func trackPointer(_ point: NSPoint?, in canvas: NSView) {
        guard let point else { scrub = TabScrub(); return }
        let local = convert(point, from: canvas)
        let row = arrangedSubviews.first(where: { $0.frame.contains(local) }) as? NSButton
        if scrub.moved(to: point.y, row: row?.tag), let row { selectTab(row) }
    }

    private var pinnedID: CGWindowID = 0
    @objc private func selectTab(_ sender: NSButton) {
        let script = NSAppleScript(source: "tell application id \"com.apple.Safari\"\nset w to window id \(pinnedID)\nset current tab of w to tab \(sender.tag) of w\nend tell")
        script?.executeAndReturnError(nil)
    }
}
