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

struct TabSnapshot {
    let urls: [String]
    let titles: [String]
    let selected: Int

    private typealias Descriptor = NSAppleEventDescriptor
    private static func code(_ text: String) -> UInt32 { text.utf8.reduce(0) { $0 << 8 | UInt32($1) } }
    private static func object(_ kind: String, _ form: String, _ key: Descriptor, in container: Descriptor) -> Descriptor {
        let record = Descriptor.record()
        record.setDescriptor(Descriptor(typeCode: code(kind)), forKeyword: code("want"))
        record.setDescriptor(Descriptor(enumCode: code(form)), forKeyword: code("form"))
        record.setDescriptor(key, forKeyword: code("seld"))
        record.setDescriptor(container, forKeyword: code("from"))
        return record.coerce(toDescriptorType: code("obj "))!
    }
    private static func property(_ name: String, of container: Descriptor) -> Descriptor {
        object("prop", "prop", Descriptor(typeCode: code(name)), in: container)
    }
    private static func window(_ id: CGWindowID) -> Descriptor {
        object("cwin", "ID  ", Descriptor(int32: Int32(bitPattern: id)), in: .null())
    }
    static func select(_ index: Int, in id: CGWindowID) -> Bool {
        let target = window(id)
        let event = Descriptor(eventClass: code("core"), eventID: code("setd"), targetDescriptor: Descriptor(bundleIdentifier: "com.apple.Safari"), returnID: -1, transactionID: 0)
        event.setParam(property("cTab", of: target), forKeyword: code("----"))
        event.setParam(object("bTab", "indx", Descriptor(int32: Int32(index)), in: target), forKeyword: code("data"))
        do {
            _ = try event.sendEvent(options: [.noReply, .neverInteract], timeout: 0.5)
            return true
        } catch { return false }
    }
    static func read(_ id: CGWindowID) -> Self? {
        func get(_ spec: Descriptor) -> Descriptor? {
            let event = Descriptor(eventClass: code("core"), eventID: code("getd"), targetDescriptor: Descriptor(bundleIdentifier: "com.apple.Safari"), returnID: -1, transactionID: 0)
            event.setParam(spec, forKeyword: code("----"))
            return try? event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 0.5).paramDescriptor(forKeyword: code("----"))
        }
        let window = window(id)
        let all = Descriptor(descriptorType: code("abso"), data: Descriptor(enumCode: code("all ")).data)!
        let tabs = object("bTab", "indx", all, in: window)
        guard let urls = get(property("pURL", of: tabs)), urls.numberOfItems > 0,
              let names = get(property("pnam", of: tabs)), names.numberOfItems == urls.numberOfItems,
              let index = get(property("pidx", of: property("cTab", of: window))) else { return nil }
        let indices = 1...urls.numberOfItems
        return Self(urls: indices.map { urls.atIndex($0)?.stringValue ?? "" },
                    titles: indices.map { names.atIndex($0)?.stringValue ?? "" }, selected: Int(index.int32Value))
    }
}

@MainActor final class TabPreview: NSStackView {
    var tabCount: Int { displayedURLs.count }
    var revision = 0
    func show(in canvas: NSView, windowID: CGWindowID, expanded: Bool = false, snapshot: TabSnapshot? = nil) {
        revision &+= 1
        guard let tabs = snapshot ?? TabSnapshot.read(windowID) else { return }
        let newURLs = tabs.urls, newTitles = tabs.titles
        let capacity = max(1, Int((canvas.bounds.height - 20) / 28))
        let first = expanded ? 1 : max(1, newURLs.count - capacity + 1)
        let changedSelection = selectedIndex != tabs.selected
        selectedIndex = tabs.selected
        if superview === canvas, pinnedID == windowID, self.expanded == expanded,
           displayedURLs == newURLs, displayedTitles == newTitles, (arrangedSubviews.first as? NSButton)?.tag == first {
            if changedSelection { updateSelection(); if expanded { scrollSelectionIntoView() } }
            return
        }
        pendingHover = nil
        displayedURLs = newURLs
        displayedTitles = newTitles
        self.expanded = expanded
        arrangedSubviews.forEach { $0.removeFromSuperview() }
        orientation = .vertical
        spacing = 4
        edgeInsets = NSEdgeInsets(top: 6, left: 5, bottom: 6, right: 5)
        wantsLayer = true
        var panelColor = NSColor.black.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            panelColor = NSColor.windowBackgroundColor.cgColor
        }
        layer?.backgroundColor = panelColor
        layer?.cornerRadius = 8
        let cache = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Safari/Favicon Cache")
        var db: OpaquePointer?
        sqlite3_open_v2(cache.appendingPathComponent("favicons.db").path, &db, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(db) }
        var query: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT uuid FROM page_url WHERE url = ?", -1, &query, nil)
        defer { sqlite3_finalize(query) }

        for i in first...newURLs.count {
            let url = newURLs[i - 1]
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
                button.title = newTitles[i - 1]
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
            if expanded && newURLs.count > 1 {
                let x = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close tab")!, target: self, action: #selector(closeRow(_:)))
                x.tag = i
                x.isBordered = false
                x.toolTip = "Close tab"
                x.frame = NSRect(x: 207, y: 1, width: 22, height: 22)
                x.wantsLayer = true
                x.layer?.backgroundColor = panelColor
                button.addSubview(x)
            }
        }
        if expanded {
            let add = NSButton(title: "New Tab", image: NSImage(systemSymbolName: "plus", accessibilityDescription: nil)!, target: self, action: #selector(addTab))
            add.imagePosition = .imageLeading
            add.alignment = .left
            add.isBordered = false
            addArrangedSubview(add)
            add.widthAnchor.constraint(equalToConstant: 230).isActive = true
            add.heightAnchor.constraint(equalToConstant: 24).isActive = true
        }
        updateSelection()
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

    private func updateSelection() {
        for case let button as NSButton in arrangedSubviews where button.tag > 0 {
            let selected = button.tag == selectedIndex
            button.wantsLayer = true
            button.layer?.cornerRadius = 5
            button.layer?.backgroundColor = selected ? NSColor.controlAccentColor.withAlphaComponent(0.32).cgColor : nil
            button.layer?.borderWidth = selected ? 1 : 0
            button.layer?.borderColor = NSColor.controlAccentColor.cgColor
            button.setAccessibilitySelected(selected)
        }
    }
    private var selectedIndex = 0
    func scrollSelectionIntoView() {
        guard selectedIndex > 0, let row = arrangedSubviews.first(where: { $0.tag == selectedIndex }) else { return }
        row.scrollToVisible(row.bounds)
    }

    private var displayedTitles: [String] = []
    private var scrub = TabScrub()
    private var pendingHover: Int?
    private var lastRowMovement = -Double.infinity
    private var lastHoverSelection = -Double.infinity
    var isScrubbing: Bool { CACurrentMediaTime() - lastRowMovement < 0.2 }
    func trackPointer(_ point: NSPoint?, in canvas: NSView) {
        guard let point else { scrub = TabScrub(); pendingHover = nil; return }
        let local = convert(point, from: canvas)
        let row = arrangedSubviews.first(where: { $0.frame.contains(local) }) as? NSButton
        let moved = scrub.moved(to: point.y, row: row?.tag)
        guard let row, row.tag > 0, local.x < row.frame.maxX - 24 else { pendingHover = nil; return }
        let now = CACurrentMediaTime()
        if moved {
            lastRowMovement = now
            pendingHover = row.tag
            return
        }
        guard pendingHover == row.tag else { pendingHover = nil; return }
        // A settled row can switch on the next refresh. Bound repeated switches
        // during a sweep so Safari can finish drawing the most recent request.
        if now - lastHoverSelection >= 0.06 {
            lastHoverSelection = now
            selectTab(row)
        }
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

    @objc private func addTab() {
        guard let host = superview else { return }
        let script = NSAppleScript(source: "tell application id \"com.apple.Safari\" to tell window id \(pinnedID) to set current tab to (make new tab at end of tabs)")
        var error: NSDictionary?
        script?.executeAndReturnError(&error)
        guard error == nil else { NSSound.beep(); return }
        show(in: host, windowID: pinnedID, expanded: true)
        scrollSelectionIntoView()
    }
    private var pinnedID: CGWindowID = 0
    @objc private func selectTab(_ sender: NSButton) {
        pendingHover = nil
        guard TabSnapshot.select(sender.tag, in: pinnedID) else { return }
        revision &+= 1
        selectedIndex = sender.tag
        updateSelection()
    }
}
