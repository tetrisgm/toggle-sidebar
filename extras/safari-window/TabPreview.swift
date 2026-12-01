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

// Safari's tab scripting objects are addressed by their one-based position.
@MainActor func closeSafariTab(windowID: CGWindowID, index: Int, count: Int, expectedURL: String? = nil) -> Bool {
    guard count > 1, (1...count).contains(index) else { return false }
    var guardURL = ""
    if let expectedURL {
        let quoted = expectedURL.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        guardURL = "if URL of t is not \"\(quoted)\" then return false"
    }
    let script = NSAppleScript(source: """
        tell application id "com.apple.Safari"
            set w to window id \(windowID)
            if (count of tabs of w) is not \(count) then return false
            set t to tab \(index) of w
            \(guardURL)
            close t
            return true
        end tell
        """)
    return script?.executeAndReturnError(nil).booleanValue == true
}

@MainActor final class TabPreview: NSStackView {
    func show(in canvas: NSView, windowID: CGWindowID, expanded: Bool = false) {
        let script = NSAppleScript(source: "tell application id \"com.apple.Safari\" to tell window id \(windowID) to get {URL of every tab, name of every tab, index of current tab}")
        var error: NSDictionary?
        guard let result = script?.executeAndReturnError(&error), error == nil, let urls = result.atIndex(1), urls.numberOfItems > 0 else { return }
        let titles = result.atIndex(2)
        let newURLs = (1...urls.numberOfItems).map { urls.atIndex($0)?.stringValue ?? "" }
        let newTitles = (1...urls.numberOfItems).map { titles?.atIndex($0)?.stringValue ?? "" }
        let capacity = max(1, Int((canvas.bounds.height - 20) / 28))
        let first = expanded ? 1 : max(1, urls.numberOfItems - capacity + 1)
        selectedIndex = Int(result.atIndex(3)?.int32Value ?? 0)
        if superview === canvas, pinnedID == windowID, self.expanded == expanded,
           displayedURLs == newURLs, displayedTitles == newTitles, (arrangedSubviews.first as? NSButton)?.tag == first {
            return
        }
        displayedURLs = newURLs
        displayedTitles = newTitles
        self.expanded = expanded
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
            if expanded && urls.numberOfItems > 1 {
                let x = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close tab")!, target: self, action: #selector(closeRow(_:)))
                x.tag = i
                x.isBordered = false
                x.toolTip = "Close tab"
                x.frame = NSRect(x: 207, y: 1, width: 22, height: 22)
                x.wantsLayer = true
                x.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
                button.addSubview(x)
            }
        }
        pinnedID = windowID
        if superview == nil {
            canvas.addSubview(self)
            translatesAutoresizingMaskIntoConstraints = false
            leadingAnchor.constraint(equalTo: canvas.leadingAnchor).isActive = true
            topAnchor.constraint(equalTo: canvas.topAnchor, constant: 4).isActive = true
        }
        if expanded, let scroll = canvas.enclosingScrollView {
            canvas.frame.size.height = max(scroll.contentSize.height, fittingSize.height + 4)
            canvas.layoutSubtreeIfNeeded()
        }
    }

    private var selectedIndex = 0
    func scrollSelectionIntoView() {
        guard let row = arrangedSubviews.first(where: { $0.tag == selectedIndex }) else { return }
        row.scrollToVisible(row.bounds)
    }

    private var displayedTitles: [String] = []
    private var scrub = TabScrub()
    func trackPointer(_ point: NSPoint?, in canvas: NSView) {
        guard let point else { scrub = TabScrub(); return }
        let local = convert(point, from: canvas)
        let row = arrangedSubviews.first(where: { $0.frame.contains(local) }) as? NSButton
        if scrub.moved(to: point.y, row: row?.tag), let row, local.x < row.frame.maxX - 24 { selectTab(row) }
    }

    private var displayedURLs: [String] = []
    private var expanded = false
    @objc private func closeRow(_ sender: NSButton) { closeIndex(sender.tag) }
    private func closeIndex(_ index: Int) {
        guard displayedURLs.indices.contains(index - 1), let host = superview else { return }
        _ = closeSafariTab(windowID: pinnedID, index: index, count: displayedURLs.count, expectedURL: displayedURLs[index - 1])
        scrub = TabScrub()
        show(in: host, windowID: pinnedID, expanded: expanded)
    }
    func closeAt(_ point: NSPoint, in canvas: NSView) -> Bool {
        let local = convert(point, from: canvas)
        guard visibleRect.contains(local),
              let button = arrangedSubviews.first(where: { $0.frame.contains(local) }) as? NSButton else { return false }
        closeIndex(button.tag)
        return true
    }

    private var pinnedID: CGWindowID = 0
    @objc private func selectTab(_ sender: NSButton) {
        let script = NSAppleScript(source: "tell application id \"com.apple.Safari\"\nset w to window id \(pinnedID)\nset current tab of w to tab \(sender.tag) of w\nend tell")
        script?.executeAndReturnError(nil)
    }
}
