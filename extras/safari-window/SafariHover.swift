import Cocoa

func tabSelectionEvent(_ index: Int) -> NSAppleEventDescriptor {
  func object(_ kind: OSType, in container: NSAppleEventDescriptor, form: OSType, key: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
    let record = NSAppleEventDescriptor.record()
    record.setDescriptor(NSAppleEventDescriptor(typeCode: kind), forKeyword: UInt32(keyAEDesiredClass))
    record.setDescriptor(container, forKeyword: UInt32(keyAEContainer))
    record.setDescriptor(NSAppleEventDescriptor(enumCode: form), forKeyword: UInt32(keyAEKeyForm))
    record.setDescriptor(key, forKeyword: UInt32(keyAEKeyData))
    return record.coerce(toDescriptorType: UInt32(typeObjectSpecifier))!
  }
  let window = object(0x6377696e, in: NSAppleEventDescriptor.null(), form: UInt32(formAbsolutePosition), key: NSAppleEventDescriptor(int32: 1))
  let tab = object(0x62546162, in: window, form: UInt32(formAbsolutePosition), key: NSAppleEventDescriptor(int32: Int32(index))) // bTab
  let currentTab = object(UInt32(typeProperty), in: window, form: UInt32(formPropertyID), key: NSAppleEventDescriptor(typeCode: 0x63546162)) // cTab
  let event = NSAppleEventDescriptor(eventClass: UInt32(kAECoreSuite), eventID: UInt32(kAESetData), targetDescriptor: NSAppleEventDescriptor(bundleIdentifier: "com.apple.Safari"), returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
  event.setParam(currentTab, forKeyword: UInt32(keyDirectObject))
  event.setParam(tab, forKeyword: UInt32(keyAEData))
  return event
}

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

// Only the newest requested tab waits behind an in-flight Safari event.
final class ViewerTabSwitcher {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "safari-window.tabs", qos: .userInteractive)
    private var pending: Int?
    private var working = false
    private var enabled = true
    func select(_ index: Int) {
        lock.lock()
        guard enabled else { lock.unlock(); return }
        pending = index
        guard !working else { lock.unlock(); return }
        working = true; lock.unlock()
        queue.async { [self] in
            while true {
                lock.lock()
                guard enabled, let index = pending else { working = false; lock.unlock(); return }
                pending = nil; lock.unlock()
                do {
                    let reply = try tabSelectionEvent(index).sendEvent(options: .waitForReply, timeout: 1)
                    let code = reply.paramDescriptor(forKeyword: UInt32(keyErrorNumber))?.int32Value ?? 0
                    if code != 0 { diagnostic("hover tab error=\(code)") }
                } catch { diagnostic("hover tab event failed: \(error.localizedDescription)") }
            }
        }
    }
    func stop() { lock.lock(); enabled = false; pending = nil; lock.unlock() }
}

@MainActor final class SafariHover {
    let window: AXUIElement
    let app: AXUIElement
    let switcher = ViewerTabSwitcher()
    var onToolbar: ((Bool) -> Void)?
    var onFailure: ((String) -> Void)?
    var bounds: CGRect
    private(set) var revealed = false
    private(set) var rows: [CGRect] = []
    private var rowElements: [AXUIElement] = []
    private var intent = HoverIntent()
    private var desired = false
    private var stopped = false
    private var transition: Task<Void, Never>?
    private var lastRows: TimeInterval = 0
    private var shown: Int?
    private var toolbar = false
    private var savedLayout: String?
    private var zone: CGFloat = 75
    private var dwell = 0.04
    private var slop: CGFloat = 8
    private let keep: CGFloat = 340
    private let scrubWidth: CGFloat = 160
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
    func setLayout(_ name: String) throws {
        guard let item = layouts().first(where: { axValue($0, "AXTitle") as? String == name }),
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
    private func readRows() {
        guard let (tabs, _) = tabParts() else { rows = []; rowElements = []; return }
        let children = axValue(tabs, "AXChildren") as? [AXUIElement] ?? []
        var elements: [AXUIElement] = []
        var frames: [CGRect] = []
        for el in children {
            var raw: CFArray?
            let code = AXUIElementCopyMultipleAttributeValues(el, ["AXRole", "AXPosition", "AXSize"] as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
            guard code == .success, let values = raw as? [Any], values.count == 3 else { continue }
            guard values[0] as? String == "AXRadioButton" else { continue }
            let pointValue = values[1] as CFTypeRef, sizeValue = values[2] as CFTypeRef
            guard CFGetTypeID(pointValue) == AXValueGetTypeID(), CFGetTypeID(sizeValue) == AXValueGetTypeID() else { rows = []; rowElements = []; return }
            var point = CGPoint.zero; var size = CGSize.zero
            guard AXValueGetValue(pointValue as! AXValue, .cgPoint, &point), AXValueGetValue(sizeValue as! AXValue, .cgSize, &size), size.height > 0 else { rows = []; rowElements = []; return }
            elements.append(el); frames.append(CGRect(origin: point, size: size))
        }
        rowElements = elements; rows = frames; lastRows = ProcessInfo.processInfo.systemUptime
    }
    func tick(_ point: CGPoint?) {
        guard !stopped, !testing else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let inWindow = point.map { bounds.contains($0) } ?? false
        if let p = point, inWindow, p.y < bounds.minY + 8 {
            setToolbar(true)
        } else if point == nil || !inWindow || (point!.y > bounds.minY + 100) { setToolbar(false) }
        guard let p = point, inWindow else { intent.reset(); request(false); return }
        let x = p.x - bounds.minX
        if desired {
            if x > keep { intent.reset(); request(false); return }
            if revealed, transition == nil {
                if now - lastRows > 0.4 { readRows() }
                let hits = rows.enumerated().filter { $0.element.contains(p) && p.x < $0.element.minX + scrubWidth }
                if hits.count == 1 {
                    let index = hits[0].offset + 1
                    if index != shown { shown = index; switcher.select(index); diagnostic("viewer hover tab=\(index)") }
                }
            }
        } else if x < zone, p.y > bounds.minY + 8 {
            if intent.settled(p, at: now, delay: dwell, slop: slop) { request(true) }
        } else { intent.reset() }
    }
    private func setToolbar(_ visible: Bool) {
        guard visible != toolbar else { return }
        toolbar = visible; onToolbar?(visible)
    }
    func request(_ visible: Bool) {
        guard !stopped else { return }
        desired = visible
        guard transition == nil, desired != revealed else { return }
        transition = Task { @MainActor [self] in
            defer { transition = nil }
            do {
                while !stopped, desired != revealed {
                    try Task.checkCancellation()
                    let show = desired
                    if !show, let (_, splitter) = tabParts(), let width = axValue(splitter, "AXValue") as? Double, width > 80 {
                        try? String(Int(width)).write(to: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/safari-tabcol-width"), atomically: true, encoding: .utf8)
                    }
                    try setLayout(show ? "Vertical" : "Compact")
                    if show {
                        let widthFile = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/safari-tabcol-width")
                        let width = max(120, Int((try? String(contentsOf: widthFile, encoding: .utf8)) ?? "240") ?? 240)
                        var ready = false
                        for _ in 0..<30 {
                            try Task.checkCancellation()
                            if let (_, splitter) = tabParts() {
                                try axSet(splitter, "AXValue", NSNumber(value: width))
                                readRows()
                                if !rows.isEmpty { ready = true; break }
                            }
                            try await Task.sleep(nanoseconds: 16_000_000)
                        }
                        guard ready else { throw Failure.message("Safari's vertical tab rows did not become ready.") }
                    } else { rows = []; rowElements = []; shown = nil }
                    revealed = show; diagnostic("viewer tabs \(show ? "shown" : "hidden") rows=\(rows.count)")
                }
            } catch is CancellationError {
            } catch { onFailure?(error.localizedDescription); diagnostic("viewer hover error: \(error.localizedDescription)") }
        }
    }
    func settle() async throws {
        if let transition { await transition.value }
        guard desired == revealed else { throw Failure.message("Tab layout transition did not finish.") }
    }
    func verify() async throws {
        testing = true
        defer { testing = false }
        request(true); try await settle()
        guard rows.count > 1 else { throw Failure.message("Expected at least two tab rows for the hover check.") }
        let original = rowElements.firstIndex { (axValue($0, "AXValue") as? NSNumber)?.boolValue == true }
        let target = original == 0 ? 1 : 0
        switcher.select(target + 1)
        var selected = false
        for _ in 0..<40 {
            if (axValue(rowElements[target], "AXValue") as? NSNumber)?.boolValue == true { selected = true; break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        if let original { switcher.select(original + 1) }
        guard selected else { throw Failure.message("Safari did not acknowledge direct hover tab selection.") }
        diagnostic("PASS viewer hover: expanded \(rows.count) rows and selected tab \(target + 1)")
        request(false); try await settle()
        guard tabParts() == nil else { throw Failure.message("Compact left the vertical column present.") }
        diagnostic("PASS viewer hover: Compact removed the vertical column")
    }
    func stop() {
        stopped = true; desired = false
        transition?.cancel(); transition = nil
        switcher.stop(); setToolbar(false)
        if let savedLayout { try? setLayout(savedLayout) }
        rows = []; rowElements = []
    }
}
