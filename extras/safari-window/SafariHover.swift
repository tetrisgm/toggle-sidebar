import Cocoa

struct HoverIntent {
    var anchor: CGPoint?
    var since: TimeInterval = 0
    mutating func reset() { anchor = nil }
    mutating func settled(_ point: CGPoint, at now: TimeInterval, delay: TimeInterval, slop: CGFloat) -> Bool {
        if anchor == nil || hypot(point.x - anchor!.x, point.y - anchor!.y) > slop {
            anchor = point; since = now
        }
        return now - since >= delay
    }
}

@MainActor final class SafariHover {
    let window: AXUIElement
    let app: AXUIElement
    var onToolbar: ((Bool) -> Void)?
    var onFailure: ((String) -> Void)?
    var bounds: CGRect
    private(set) var revealed = false
    private(set) var rows: [CGRect] = []
    private var rowElements: [AXUIElement] = []
    private var intent = HoverIntent()
    private var desired = false
    private var wantsIcons = false
    private var showingIcons = false
    private var startPage = false
    private var pointerAtTop = false
    private var iconPreviewUntil: TimeInterval = 0

    func previewNewTab() {
        iconPreviewUntil = ProcessInfo.processInfo.systemUptime + 2.5
        request(desired)
    }

    func refreshStartPage() {
        let document = axValue(window, "AXDocument") as? String
        let title = axValue(window, "AXTitle") as? String
        startPage = (title == "Untitled" && document == nil) || title == "Start Page" || title == "New Tab" || document == "about:blank" || document == "favorites://"
        request(desired)
    }
    private var stopped = false
    private var transition: Task<Void, Never>?
    private var lastRows: TimeInterval = 0
    private var rowRefresh: Task<Void, Never>?
    private var shown: Int?
    private(set) var toolbar = false
    private var savedLayout: String?
    private var zone: CGFloat = 75
    private var dwell = 0.04
    private var slop: CGFloat = 8
    private let keep: CGFloat = 340
    private var lastSelectionAttempt: TimeInterval = 0
    var testing = false

    init(window: AXUIElement, app: AXUIElement, bounds: CGRect) {
        self.window = window; self.app = app; self.bounds = bounds
        savedLayout = selectedLayout()
        if let data = try? Data(contentsOf: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/edge-sidebar.json")),
           let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let rule = config["com.apple.Safari"] as? [String: Any] {
            zone = CGFloat(rule["zone"] as? Double ?? 75)
            dwell = max(0, rule["hoverDelay"] as? Double ?? 0.04)
            slop = CGFloat(rule["hoverSlop"] as? Double ?? 8)
        }
    }
    func menuItem(_ title: String) -> AXUIElement? {
        guard let raw = axValue(app, "AXMenuBar") else { return nil }
        let bar = raw as! AXUIElement
        let items = axValue(bar, "AXChildren") as? [AXUIElement] ?? []
        guard let view = items.first(where: { axValue($0, "AXTitle") as? String == "View" }) else { return nil }
        for menu in axValue(view, "AXChildren") as? [AXUIElement] ?? [] {
            if let item = (axValue(menu, "AXChildren") as? [AXUIElement] ?? []).first(where: { axValue($0, "AXTitle") as? String == title }) { return item }
        }
        return nil
    }
    private func layouts() -> [AXUIElement] {
        guard let item = menuItem("Tab Layout") else { return [] }
        return (axValue(item, "AXChildren") as? [AXUIElement] ?? []).flatMap { axValue($0, "AXChildren") as? [AXUIElement] ?? [] }
    }
    private func selectedLayout() -> String? {
        layouts().first(where: { !(axValue($0, "AXMenuItemMarkChar") as? String ?? "").isEmpty }).flatMap { axValue($0, "AXTitle") as? String }
    }
    private var layoutItems: [String: AXUIElement] = [:]
    func setLayout(_ name: String) throws {
        if let cached = layoutItems[name], AXUIElementPerformAction(cached, kAXPressAction as CFString) == .success { return }
        for item in layouts() {
            if let title = axValue(item, "AXTitle") as? String { layoutItems[title] = item }
        }
        guard let item = layoutItems[name],
              AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else {
            throw Failure.message("Safari's \(name) tab layout is unavailable.")
        }
    }
    private func splitGroup() -> AXUIElement? {
        (axValue(window, "AXChildren") as? [AXUIElement] ?? []).first { axValue($0, "AXRole") as? String == "AXSplitGroup" }
    }
    private func tabParts() -> (AXUIElement, AXUIElement)? {
        guard let group = splitGroup() else { return nil }
        let children = axValue(group, "AXChildren") as? [AXUIElement] ?? []
        let splitters = children.filter { axValue($0, "AXRole") as? String == "AXSplitter" }
        guard splitters.count >= 2, let tabs = children.first(where: { axValue($0, "AXRole") as? String == "AXOpaqueProviderGroup" }) else { return nil }
        return (tabs, splitters[1])
    }
    private func select(_ index: Int) {
        guard rowElements.indices.contains(index - 1) else { return }
        let result = AXUIElementPerformAction(rowElements[index - 1], kAXPressAction as CFString)
        if result != .success {
            diagnostic("hover tab press failed: \(result.rawValue)")
        }
    }

    private func readRows(_ tabs: AXUIElement) {
        (rowElements, rows) = Self.snapshot(tabs)
        lastRows = ProcessInfo.processInfo.systemUptime
    }
    private nonisolated static func snapshot(_ tabs: AXUIElement) -> ([AXUIElement], [CGRect]) {
        let children = axValue(tabs, "AXChildren") as? [AXUIElement] ?? []
        var elements: [AXUIElement] = []
        var frames: [CGRect] = []
        for el in children {
            var raw: CFArray?
            let code = AXUIElementCopyMultipleAttributeValues(el, ["AXRole", "AXPosition", "AXSize"] as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
            guard code == .success, let values = raw as? [Any], values.count == 3 else { continue }
            guard values[0] as? String == "AXRadioButton" else { continue }
            let pointValue = values[1] as CFTypeRef, sizeValue = values[2] as CFTypeRef
            guard CFGetTypeID(pointValue) == AXValueGetTypeID(), CFGetTypeID(sizeValue) == AXValueGetTypeID() else { continue }
            var point = CGPoint.zero; var size = CGSize.zero
            guard AXValueGetValue(pointValue as! AXValue, .cgPoint, &point), AXValueGetValue(sizeValue as! AXValue, .cgSize, &size), size.height > 0 else { continue }
            elements.append(el); frames.append(CGRect(origin: point, size: size))
        }
        return (elements, frames)
    }
    private func liveTab(at point: CGPoint) -> AXUIElement? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success,
              let (tabs, _) = tabParts() else { return nil }
        var candidate: AXUIElement?
        for _ in 0..<16 {
            guard let element = hit else { break }
            if CFEqual(element, tabs) { return candidate }
            if axValue(element, "AXRole") as? String == "AXRadioButton" { candidate = element }
            guard let parent = axValue(element, "AXParent") else { break }
            hit = (parent as! AXUIElement)
        }
        return nil
    }
    private func refreshRows() {
        guard rowRefresh == nil, let (tabs, _) = tabParts() else { return }
        rowRefresh = Task { @MainActor [weak self] in
            let result = await Task.detached { Self.snapshot(tabs) }.value
            guard let self, !Task.isCancelled else { return }
            rowRefresh = nil
            guard revealed, desired, !stopped else { return }
            (rowElements, rows) = result
            lastRows = ProcessInfo.processInfo.systemUptime
        }
    }
    func tick(_ point: CGPoint?, nearTop: Bool = false, editing: Bool = false) {
        guard !stopped, !testing else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let inWindow = point.map { bounds.contains($0) } ?? false
        pointerAtTop = nearTop
        setToolbar(nearTop || editing)
        if nearTop || (editing && !startPage) { intent.reset(); request(false); return }
        guard let p = point, inWindow else { intent.reset(); request(false); return }
        let x = p.x - bounds.minX
        if desired {
            if x > max(keep, (rows.map(\.maxX).max() ?? bounds.minX) - bounds.minX) { intent.reset(); request(false); return }
            if revealed, transition == nil {
                if now - lastRows > 0.4 { refreshRows() }
                let hits = rows.indices.filter { i in
                    let row = rows[i]
                    return row.contains(p) && p.x < row.minX + 160
                }
                if hits.count == 1 {
                    let index = hits[0] + 1
                    if index != shown || now - lastSelectionAttempt >= 0.25 {
                        lastSelectionAttempt = now
                        shown = index
                        let row = rowElements[index - 1]
                        if (axValue(row, "AXValue") as? NSNumber)?.boolValue != true { select(index) }
                    }
                } else if x < 160, now - lastSelectionAttempt >= 0.25 {
                    // Relayout and scrolling can leave the bottom row missing or overlapping in the snapshot.
                    lastSelectionAttempt = now
                    if let row = liveTab(at: p), (axValue(row, "AXValue") as? NSNumber)?.boolValue != true {
                        AXUIElementPerformAction(row, kAXPressAction as CFString)
                        shown = nil
                    }
                }
            }
        } else if x < zone {
            if intent.settled(p, at: now, delay: dwell, slop: slop) { request(true) }
        } else { intent.reset() }
    }
    private func setToolbar(_ visible: Bool) {
        guard visible != toolbar else { return }
        toolbar = visible
        onToolbar?(visible)
    }
    func request(_ visible: Bool) {
        guard !stopped else { return }
        if !visible { rowRefresh?.cancel(); rowRefresh = nil }
        desired = visible
        wantsIcons = (startPage || ProcessInfo.processInfo.systemUptime < iconPreviewUntil) && !pointerAtTop && !visible
        guard transition == nil, (desired != revealed || wantsIcons != showingIcons) else { return }
        transition = Task { @MainActor [self] in
            defer { transition = nil }
            do {
                while !stopped && (desired != revealed || wantsIcons != showingIcons) {
                    try Task.checkCancellation()
                    let show = desired, icons = wantsIcons
                    if !show, let (_, splitter) = tabParts(), let width = axValue(splitter, "AXValue") as? Double, width > 80 {
                        try? String(Int(width)).write(to: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/safari-tabcol-width"), atomically: true, encoding: .utf8)
                    }
                    if !(show || icons) || !(revealed || showingIcons) { try setLayout(show || icons ? "Vertical" : "Separate") }
                    if show || icons {
                        let widthFile = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/safari-tabcol-width")
                        let width = max(120, Int((try? String(contentsOf: widthFile, encoding: .utf8)) ?? "240") ?? 240)
                        var ready = false
                        for _ in 0..<30 {
                            try Task.checkCancellation()
                            if let (tabs, splitter) = tabParts() {
                                try axSet(splitter, "AXValue", NSNumber(value: icons ? 40 : width))
                                if icons {
                                    ready = (axValue(splitter, "AXValue") as? Double).map { $0 <= 80 } ?? false
                                    if ready { break }
                                } else { readRows(tabs) }
                                if !icons && !rows.isEmpty { ready = true; break }
                            }
                            try await Task.sleep(nanoseconds: 16_000_000)
                        }
                        guard ready else { throw Failure.message("Safari's vertical tab rows did not become ready.") }
                    }
                    if !show { rows = []; rowElements = []; shown = nil }
                    showingIcons = icons
                    if icons { diagnostic("viewer new tab icon strip ready") }
                    revealed = show; diagnostic("viewer tabs \(show ? "shown" : "hidden") rows=\(rows.count)")
                }
            } catch is CancellationError {
            } catch { onFailure?(error.localizedDescription); diagnostic("viewer hover error: \(error.localizedDescription)") }
        }
    }
    func verifyIconStrip() throws {
        guard showingIcons, let (_, splitter) = tabParts(), let width = axValue(splitter, "AXValue") as? Double,
              width > 0, width <= 80 else { throw Failure.message("New tab did not show icon-only vertical tabs.") }
        diagnostic("PASS native new tab icon column width=\(width)")
    }
    func settle() async throws {
        if let transition { await transition.value }
        guard desired == revealed && wantsIcons == showingIcons else { throw Failure.message("Tab layout transition did not finish.") }
    }
    private func waitForSeparate() async throws {
        for _ in 0..<30 {
            if selectedLayout() == "Separate" { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw Failure.message("Safari did not report Separate layout.")
    }
    func verify() async throws {
        try await waitForSeparate()
        tick(CGPoint(x: bounds.midX, y: bounds.minY + 1), nearTop: true)
        guard toolbar else { throw Failure.message("First top reveal did not use Separate.") }
        tick(CGPoint(x: bounds.midX, y: bounds.midY))
        guard !toolbar else { throw Failure.message("Toolbar did not hide after leaving.") }
        testing = true
        defer { testing = false }
        request(true); try await settle()
        guard rows.count > 1 else { throw Failure.message("Expected at least two tab rows for the hover check.") }
        let original = rowElements.firstIndex { (axValue($0, "AXValue") as? NSNumber)?.boolValue == true }
        let target = original == 0 ? 1 : 0
        select(target + 1)
        var selected = false
        for _ in 0..<40 {
            if (axValue(rowElements[target], "AXValue") as? NSNumber)?.boolValue == true { selected = true; break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let edge = CGPoint(x: bounds.minX, y: bounds.midY)
        for _ in 0..<32 {
            testing = false
            tick(edge)
            testing = true
            try await Task.sleep(nanoseconds: 100_000_000)
            guard desired, revealed, transition == nil else {
                throw Failure.message("Tab column cycled with the pointer held at the left edge.")
            }
        }
        diagnostic("PASS stationary leftmost pixel: tab column stayed open for 32 samples")
        if let original { select(original + 1) }
        guard selected else { throw Failure.message("Safari did not acknowledge Accessibility tab selection.") }
        diagnostic("PASS viewer hover: expanded \(rows.count) rows and selected tab \(target + 1)")
        request(false); try await settle()
        guard tabParts() == nil else { throw Failure.message("Separate left the vertical column present.") }
        testing = false
        tick(CGPoint(x: bounds.midX, y: bounds.minY + 1), nearTop: true)
        guard toolbar else { throw Failure.message("Second top reveal did not use Separate.") }
        try await waitForSeparate()
        diagnostic("PASS viewer hover: both top reveals used Separate around vertical tabs")
    }
    func stop() {
        rowRefresh?.cancel(); rowRefresh = nil
        stopped = true; desired = false
        transition?.cancel(); transition = nil
        setToolbar(false)
        if let savedLayout { try? setLayout(savedLayout) }
        rows = []; rowElements = []
    }
}
