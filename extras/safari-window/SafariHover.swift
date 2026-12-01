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
    var bounds: CGRect
    private(set) var revealed = false
    var onPanel: ((Bool) -> Void)?
    private var intent = HoverIntent()
    private var desired = false
    var onIcons: ((Bool) -> Void)?
    private var showingIcons = false
    private var startPage = false
    private var pointerAtTop = false
    private var iconPreviewUntil: TimeInterval = 0

    func previewNewTab() {
        if showingIcons { onIcons?(true) }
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
    private(set) var toolbar = false
    private var savedLayout: String?
    private var zone: CGFloat = 75
    private var dwell = 0.04
    private var slop: CGFloat = 8
    private let keep: CGFloat = 340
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
            if x > keep { intent.reset(); request(false) }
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
        desired = visible
        let icons = (startPage || ProcessInfo.processInfo.systemUptime < iconPreviewUntil) && !pointerAtTop && !visible
        if icons != showingIcons {
            showingIcons = icons
            onIcons?(icons)
        }
        if visible != revealed {
            revealed = visible
            onPanel?(visible)
        }
    }
    func verifyIconStrip() throws {
        guard showingIcons, selectedLayout() == "Separate" else {
            throw Failure.message("Icon preview changed Safari’s tab layout.")
        }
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
        request(true)
        guard revealed, selectedLayout() == "Separate" else { throw Failure.message("Tab panel changed Safari layout.") }
        testing = false
        for _ in 0..<32 {
            tick(CGPoint(x: bounds.minX, y: bounds.midY))
            guard revealed else { throw Failure.message("Stationary left edge hid tab panel.") }
        }
        request(false)
        testing = false
        tick(CGPoint(x: bounds.midX, y: bounds.minY + 1), nearTop: true)
        guard toolbar else { throw Failure.message("Second top reveal did not use Separate.") }
        try await waitForSeparate()
        diagnostic("PASS viewer hover: both top reveals used Separate around vertical tabs")
    }
    func stop() {
        stopped = true; desired = false
        onPanel?(false)
        onIcons?(false)
        setToolbar(false)
        if let savedLayout { try? setLayout(savedLayout) }

    }
}
