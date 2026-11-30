import Cocoa
import ScreenCaptureKit
import CoreMedia
import CoreVideo

let diagnosticURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/safari-window.log")
func diagnostic(_ text: String) {
    let line = "\(Date().timeIntervalSince1970) \(text)\n"
    if !FileManager.default.fileExists(atPath: diagnosticURL.path) { FileManager.default.createFile(atPath: diagnosticURL.path, contents: nil) }
    if let h = try? FileHandle(forWritingTo: diagnosticURL) {
        defer { try? h.close() }; _ = try? h.seekToEnd(); try? h.write(contentsOf: Data(line.utf8))
    }
}
func activeDisplays() -> [CGDirectDisplayID: CGRect] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 32); var count: UInt32 = 0
    CGGetActiveDisplayList(32, &ids, &count)
    return Dictionary(uniqueKeysWithValues: ids.prefix(Int(count)).map { ($0, CGDisplayBounds($0)) })
}
// Prototype: the virtual display is process-owned and disappears on exit.
// No launch job, security preference, or persistent display profile is installed.
func axValue(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
    guard error == .success else {
        if error != .noValue && error != .attributeUnsupported { diagnostic("AX read \(name) error=\(error.rawValue)") }
        return nil
    }
    return value
}
func axSet(_ element: AXUIElement, _ name: String, _ value: CFTypeRef) throws {
    let error = AXUIElementSetAttributeValue(element, name as CFString, value)
    guard error == .success else { throw Failure.message("Safari refused \(name) (Accessibility error \(error.rawValue)).") }
}
enum Failure: Error, LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(text) = self { return text }; return nil }
}
func positionValue(_ p: CGPoint) -> AXValue { var p = p; return AXValueCreate(.cgPoint, &p)! }
func sizeValue(_ s: CGSize) -> AXValue { var s = s; return AXValueCreate(.cgSize, &s)! }
func pointOf(_ e: AXUIElement) -> CGPoint? {
    guard let raw = axValue(e, "AXPosition"), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    var p = CGPoint.zero
    return AXValueGetValue(raw as! AXValue, .cgPoint, &p) ? p : nil
}
func sizeOf(_ e: AXUIElement) -> CGSize? {
    guard let raw = axValue(e, "AXSize"), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    var s = CGSize.zero
    return AXValueGetValue(raw as! AXValue, .cgSize, &s) ? s : nil
}

// The stream renders on its own queue; only layer assignment goes to the main queue.
final class Frames: NSObject, SCStreamOutput {
    weak var view: SafariView?
    var onFrame: (() -> Void)?
    private var samples = 0
    private let pendingLock = NSLock()
    private var pendingImage: CGImage?
    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        samples += 1
        if samples <= 3 { diagnostic("sample \(samples) valid=\(buffer.isValid) image=\(buffer.imageBuffer != nil)") }
        guard type == .screen, buffer.isValid, let pixel = buffer.imageBuffer else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]
        guard attachments?.first?[.status] as? Int == SCFrameStatus.complete.rawValue else { return }
        let image = CIImage(cvPixelBuffer: pixel)
        guard let cg = context.createCGImage(image, from: image.extent) else { return }
        pendingLock.lock()
        let needsUpdate = pendingImage == nil
        pendingImage = cg
        pendingLock.unlock()
        guard needsUpdate else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            pendingLock.lock()
            let newest = pendingImage
            pendingImage = nil
            pendingLock.unlock()
            guard let layer = view?.layer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contents = newest
            CATransaction.commit()
            onFrame?()
        }
    }
    private let context = CIContext(options: [.cacheIntermediates: false])
}

final class ViewerWindow: NSPanel {
    var closePinnedTab: (() -> Bool)?
    func handleCloseShortcut(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
        if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "w",
           closePinnedTab?() == true { return true }
        return false
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleCloseShortcut(event) || super.performKeyEquivalent(with: event)
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
private final class PointerImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class SafariView: NSView {
    private let pointerImage = PointerImageView()
    private var pointerHotSpot = NSPoint.zero
    private var lastShapeUpdate: TimeInterval = 0

    func localPoint(for source: CGPoint) -> CGPoint {
        let image = imageRect
        return CGPoint(x: image.minX + (source.x - displayBounds.minX) * image.width / displayBounds.width,
                       y: image.minY + (source.y - displayBounds.minY) * image.height / displayBounds.height)
    }

    func drawPointer(at source: CGPoint) {
        let now = ProcessInfo.processInfo.systemUptime
        if pointerImage.superview == nil { addSubview(pointerImage) }
        if now - lastShapeUpdate >= 0.1 || pointerImage.isHidden {
            let cursor = NSCursor.currentSystem ?? .arrow
            pointerImage.image = cursor.image
            pointerImage.setFrameSize(cursor.image.size)
            pointerHotSpot = cursor.hotSpot
            lastShapeUpdate = now
        }
        let local = localPoint(for: source)
        pointerImage.setFrameOrigin(NSPoint(x: local.x - pointerHotSpot.x, y: local.y - pointerHotSpot.y))
        pointerImage.isHidden = false
    }

    func clearPointer() { pointerImage.isHidden = true }

    var targetPID: pid_t = 0
    var targetWindowID: CGWindowID?
    var loggedInputRoutes = Set<CGEventType.RawValue>()
    var displayBounds = CGRect.zero
    var inputEnabled = false
    var buttons = Set<CGMouseButton.RawValue>()
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isFlipped: Bool { true }
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited], owner: self))
        super.updateTrackingAreas()
    }
    var imageRect: CGRect {
        guard displayBounds.width > 0, displayBounds.height > 0 else { return .zero }
        let scale = min(bounds.width / displayBounds.width, bounds.height / displayBounds.height)
        let size = CGSize(width: displayBounds.width * scale, height: displayBounds.height * scale)
        return CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
    }
    func mapped(_ point: NSPoint) -> CGPoint {
        let rect = imageRect
        return CGPoint(x: displayBounds.minX + (point.x - rect.minX) / max(rect.width, 1) * displayBounds.width,
                       y: displayBounds.minY + (point.y - rect.minY) / max(rect.height, 1) * displayBounds.height)
    }
    var pinnedWindow: AXUIElement?
    func refreshInputWindow() {
        var id: CGWindowID = 0
        targetWindowID = pinnedWindow.flatMap { _AXUIElementGetWindow($0, &id) == .success && id != 0 ? id : nil }
    }
    func postPointerEvent(_ event: CGEvent, at point: CGPoint) {
        guard targetWindowID != nil else { return }
        event.location = point
        if let targetWindowID {
            // WindowServer field 51 identifies the receiving window. The hit-test
            // fields alone leave Safari using the viewer’s local coordinates.
            event.setIntegerValueField(CGEventField(rawValue: 51)!, value: Int64(targetWindowID))
            CGEventSetWindowLocation(event, CGPoint(x: point.x - displayBounds.minX, y: point.y - displayBounds.minY))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(targetWindowID))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(targetWindowID))
        }
        if event.type == .leftMouseDown || event.type == .scrollWheel,
           loggedInputRoutes.insert(event.type.rawValue).inserted {
            diagnostic("pointer event type=\(event.type.rawValue) destination=\(targetWindowID ?? 0) insideDisplay=\(displayBounds.contains(point))")
        }
        event.postToPid(targetPID)
    }
    func postMouse(_ event: NSEvent, _ type: CGEventType, _ button: CGMouseButton) {
        guard inputEnabled else { return }
        let local = convert(event.locationInWindow, from: nil)
        guard imageRect.contains(local) || !buttons.isEmpty else { return }
        let point = mapped(local)
        guard let cg = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return }
        cg.flags = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
        if let original = event.cgEvent {
            cg.timestamp = original.timestamp
            for field in [CGEventField.mouseEventNumber, .mouseEventClickState, .mouseEventDeltaX, .mouseEventDeltaY] {
                cg.setIntegerValueField(field, value: original.getIntegerValueField(field))
            }
        }
        postPointerEvent(cg, at: point)
    }
    var handOffPointer: (() -> Bool)?
    override func mouseMoved(with e: NSEvent) {
        guard handOffPointer?() != true else { return }
        postMouse(e, .mouseMoved, .left)
    }
    private var pendingPress: (element: AXUIElement, down: NSEvent)?
    private func clickableElement(at point: CGPoint) -> AXUIElement? {
        let app = AXUIElementCreateApplication(targetPID)
        AXUIElementSetMessagingTimeout(app, 0.1)
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &element) == .success else { return nil }
        for _ in 0..<4 {
            guard let current = element else { break }
            let role = axValue(current, "AXRole") as? String
            if role == "AXLink" || role == "AXButton" {
                var actions: CFArray?
                if AXUIElementCopyActionNames(current, &actions) == .success,
                   (actions as? [String])?.contains(kAXPressAction as String) == true { return current }
            }
            guard role != "AXWebArea", let parent = axValue(current, "AXParent") else { break }
            element = (parent as! AXUIElement)
        }
        return nil
    }
    override func mouseDown(with e: NSEvent) {
        if e.modifierFlags.contains([.command, .option]) { window?.performDrag(with: e); return }
        guard inputEnabled, imageRect.contains(convert(e.locationInWindow, from: nil)) else { return }
        window?.makeFirstResponder(self)
        buttons.insert(CGMouseButton.left.rawValue)
        let local = convert(e.locationInWindow, from: nil)
        if e.modifierFlags.intersection([.command, .option, .shift, .control]).isEmpty,
           let element = clickableElement(at: mapped(local)) {
            pendingPress = (element, e)
            return
        }
        postMouse(e, .leftMouseDown, .left)
    }
    override func mouseUp(with e: NSEvent) {
        defer { buttons.remove(CGMouseButton.left.rawValue) }
        if let press = pendingPress {
            pendingPress = nil
            let result = AXUIElementPerformAction(press.element, kAXPressAction as CFString)
            // A timeout may follow a successful action. Never replay that click.
            if result == .success || result == .cannotComplete { return }
            postMouse(press.down, .leftMouseDown, .left)
        }
        postMouse(e, .leftMouseUp, .left)
    }
    override func mouseDragged(with e: NSEvent) {
        if let press = pendingPress {
            let delta = NSPoint(x: e.locationInWindow.x - press.down.locationInWindow.x,
                                y: e.locationInWindow.y - press.down.locationInWindow.y)
            if hypot(delta.x, delta.y) < 3 { return }
            pendingPress = nil
            postMouse(press.down, .leftMouseDown, .left)
        }
        postMouse(e, .leftMouseDragged, .left)
    }
    override func rightMouseDown(with e: NSEvent) { guard inputEnabled, imageRect.contains(convert(e.locationInWindow, from: nil)) else { return }; buttons.insert(CGMouseButton.right.rawValue); postMouse(e, .rightMouseDown, .right) }
    override func rightMouseUp(with e: NSEvent) { postMouse(e, .rightMouseUp, .right); buttons.remove(CGMouseButton.right.rawValue) }
    override func rightMouseDragged(with e: NSEvent) { postMouse(e, .rightMouseDragged, .right) }
    override func otherMouseDown(with e: NSEvent) { guard inputEnabled, imageRect.contains(convert(e.locationInWindow, from: nil)) else { return }; buttons.insert(CGMouseButton.center.rawValue); postMouse(e, .otherMouseDown, .center) }
    override func otherMouseUp(with e: NSEvent) { postMouse(e, .otherMouseUp, .center); buttons.remove(CGMouseButton.center.rawValue) }
    override func otherMouseDragged(with e: NSEvent) { postMouse(e, .otherMouseDragged, .center) }
    override func scrollWheel(with e: NSEvent) {
        guard inputEnabled else { return }
        // Preserve precise scrolling, momentum and phase from the original event.
        let cg = e.cgEvent?.copy() ?? CGEvent(
            scrollWheelEvent2Source: nil, units: e.hasPreciseScrollingDeltas ? .pixel : .line,
            wheelCount: 2, wheel1: Int32(e.scrollingDeltaY.rounded()), wheel2: Int32(e.scrollingDeltaX.rounded()), wheel3: 0)
        guard let cg else { return }
        let local = convert(e.locationInWindow, from: nil)
        guard imageRect.contains(local) else { return }
        postPointerEvent(cg, at: mapped(local))
    }
    override func keyDown(with e: NSEvent) {
        if (window as? ViewerWindow)?.handleCloseShortcut(e) != true { forwardKey(e) }
    }
    override func keyUp(with e: NSEvent) { forwardKey(e) }
    override func flagsChanged(with e: NSEvent) { forwardKey(e) }
    func forwardKey(_ e: NSEvent) {
        guard inputEnabled else { return }
        e.cgEvent?.copy()?.postToPid(targetPID)
    }
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        // Keep the wrapper's escape and quit commands local.
        if e.modifierFlags.contains(.command), ["q", "."].contains(e.charactersIgnoringModifiers ?? "") { return false }
        guard inputEnabled else { return false }
        forwardKey(e); return true
    }
    func releaseButtons() {
        if pendingPress != nil { buttons.remove(CGMouseButton.left.rawValue); pendingPress = nil }
        guard targetPID != 0 else { return }
        for raw in buttons {
            let button = CGMouseButton(rawValue: raw) ?? .left
            let type: CGEventType = button == .left ? .leftMouseUp : button == .right ? .rightMouseUp : .otherMouseUp
            CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: displayBounds.origin, mouseButton: button)?.postToPid(targetPID)
        }
        buttons.removeAll()
    }
}

// Drag the installed bundle into a Settings pane that accepts application files.
@MainActor final class AppIconDragView: NSImageView, NSDraggingSource {
    override func mouseDown(with event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: Bundle.main.bundleURL as NSURL)
        item.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [item], event: event, source: self)
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
}

@MainActor final class App: NSObject, NSApplicationDelegate, NSWindowDelegate, SCStreamDelegate {
    var window: ViewerWindow!
    var controls: NSStackView!
    var screenPermission: NSButton!
    var accessibilityPermission: NSButton!
    var screenAccessConfirmed = false
    var permissionTimer: Timer?
    var continueAfterPermissions = false
    var permissionRequestRunning = false
    var installed: Bool {
        let path = Bundle.main.bundleURL.resolvingSymlinksInPath().path
        return path.hasPrefix("/Applications/") || path.hasPrefix(NSHomeDirectory() + "/Applications/")
    }
    var permissionRows: NSStackView!
    var dragHelp: NSView!
    let readySize = NSSize(width: 360, height: 100)
    let setupSize = NSSize(width: 540, height: 310)
    var startTask: Task<Void, Never>?
    var resizeTask: Task<Void, Never>?
    var signalSources: [DispatchSourceSignal] = []
    let status = NSTextField(wrappingLabelWithString: "")
    let startButton = NSButton(title: "Pin Safari in Fullscreen Window", target: nil, action: nil)
    let stopButton = NSButton(title: "Restore Safari", target: nil, action: nil)
    let canvas = SafariView()
    let frames = Frames()
    var display: SidebarVirtualDisplay?
    var stream: SCStream?
    var safariWindow: AXUIElement?
    var safariApp: AXUIElement?
    var savedPosition = CGPoint.zero
    var savedSize = CGSize.zero
    var canvasBottom: NSLayoutConstraint!
    var toolbarChanged = false
    var receivedFrame = false
    var originalDisplays: [CGDirectDisplayID: CGRect] = [:]
    var busy = false
    var closing = false
    var terminationReady = false
    var active = false
    var heartbeat: Timer?
    var pointerDisplayLink: CADisplayLink?
    var hover: SafariHover?
    var lastHitCheck: TimeInterval = 0
    var viewerHit = false
    var lastFailure: String?
    var verifiedSession = false
    let frameQueue = DispatchQueue(label: "safari-window.frames", qos: .userInteractive)

    func applicationDidFinishLaunching(_ note: Notification) {
        diagnostic("launched; screen=\(CGPreflightScreenCaptureAccess()) accessibility=\(AXIsProcessTrusted())")
        window = ViewerWindow(contentRect: NSRect(x: 0, y: 0, width: setupSize.width, height: setupSize.height), styleMask: [.nonactivatingPanel, .titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Fullscreen Window for Safari"
        window.contentMinSize = setupSize
        window.delegate = self
        window.hidesOnDeactivate = false
        window.acceptsMouseMovedEvents = true
        window.isReleasedWhenClosed = false
        window.center()
        let content = window.contentView!
        screenPermission = NSButton(title: "Enable Screen Recording", target: self, action: #selector(requestScreenPermission))
        accessibilityPermission = NSButton(title: "Enable Accessibility", target: self, action: #selector(requestAccessibilityPermission))
        startButton.target = self; startButton.action = #selector(start)
        stopButton.target = self; stopButton.action = #selector(stop); stopButton.isEnabled = false
        func permissionRow(_ title: String, detail: String, symbol: String, button: NSButton) -> NSStackView {
            let glyph = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!)
            glyph.symbolConfiguration = .init(pointSize: 21, weight: .medium)
            glyph.contentTintColor = .controlAccentColor
            glyph.widthAnchor.constraint(equalToConstant: 30).isActive = true
            let name = NSTextField(labelWithString: title)
            name.font = .systemFont(ofSize: 13, weight: .semibold)
            let subtitle = NSTextField(labelWithString: detail)
            subtitle.textColor = .secondaryLabelColor
            let labels = NSStackView(views: [name, subtitle])
            labels.orientation = .vertical
            labels.alignment = .leading
            labels.spacing = 3
            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let row = NSStackView(views: [glyph, labels, spacer, button])
            row.spacing = 12
            row.alignment = .centerY
            return row
        }
        let screenRow = permissionRow("Screen Recording", detail: "Show Safari inside this window.", symbol: "record.circle", button: screenPermission)
        let axRow = permissionRow("Accessibility", detail: "Move and restore the Safari window.", symbol: "accessibility", button: accessibilityPermission)
        permissionRows = NSStackView(views: [screenRow, axRow])
        permissionRows.orientation = .vertical
        permissionRows.alignment = .leading
        for row in [screenRow, axRow] {
            row.widthAnchor.constraint(equalTo: permissionRows.widthAnchor, constant: -28).isActive = true
        }
        permissionRows.spacing = 14
        permissionRows.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        permissionRows.wantsLayer = true
        permissionRows.layer?.cornerRadius = 14
        permissionRows.layer?.borderWidth = 1
        permissionRows.layer?.borderColor = NSColor.separatorColor.cgColor

        let icon = AppIconDragView(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
        icon.image = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
        icon.toolTip = "Drag Safari Window into System Settings."
        icon.widthAnchor.constraint(equalToConstant: 32).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 32).isActive = true
        let dragHint = NSTextField(labelWithString: "App missing in Settings? Drag this icon into the list or click +.")
        dragHint.font = .systemFont(ofSize: 11)
        dragHint.textColor = .secondaryLabelColor
        dragHelp = NSStackView(views: [icon, dragHint])
        startButton.bezelStyle = .rounded
        startButton.controlSize = .large
        startButton.keyEquivalent = "\r"

        status.stringValue = "Open a Safari window to get started."
        status.maximumNumberOfLines = 3
        status.alignment = .center
        status.textColor = .secondaryLabelColor
        controls = NSStackView(views: [permissionRows, dragHelp, status, startButton])
        controls.orientation = .vertical
        controls.alignment = .centerX
        controls.spacing = 10
        canvas.wantsLayer = true
        canvas.layer?.backgroundColor = NSColor.black.cgColor
        canvas.layer?.contentsGravity = .resizeAspect
        canvas.isHidden = true
        for view in [controls!, canvas] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        canvasBottom = canvas.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        NSLayoutConstraint.activate([
            controls.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            controls.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            controls.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -60),
            permissionRows.widthAnchor.constraint(equalTo: controls.widthAnchor),
            status.widthAnchor.constraint(equalTo: controls.widthAnchor),
            canvas.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            canvas.topAnchor.constraint(equalTo: content.topAnchor),
            canvasBottom
        ])
        canvas.handOffPointer = { [weak self] in
            guard let self else { return false }
            self.hoverTick()
            return self.nativePointer
        }
        window.closePinnedTab = { [weak self] in self?.closePinnedTab() ?? false }
        let menu = NSMenu()
        let item = NSMenuItem(); menu.addItem(item)
        let appMenu = NSMenu(); item.submenu = appMenu
        let close = NSMenuItem(title: "Close Safari Tab", action: #selector(closeTabFromMenu), keyEquivalent: "w")
        close.target = self; appMenu.addItem(close)
        let restore = NSMenuItem(title: "Restore Safari", action: #selector(stop), keyEquivalent: "."); restore.target = self; appMenu.addItem(restore)
        let inputSettings = NSMenuItem(title: "Mouse and Keyboard Settings…", action: #selector(requestInputPermission), keyEquivalent: "")
        inputSettings.target = self; appMenu.addItem(inputSettings)
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Quit Safari Window", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        NSApp.mainMenu = menu
        updatePermissionControls()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if NSApp.isActive { self?.updatePermissionControls() } }
        }
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume(); signalSources.append(source)
        }
        diagnostic("viewer window ready id=\(window.windowNumber) visible=\(window.isVisible)")
    }
    func updatePermissionControls() {
        guard screenPermission != nil else { return }
        screenAccessConfirmed = screenAccessConfirmed || CGPreflightScreenCaptureAccess()
        screenPermission.isHidden = screenAccessConfirmed
        accessibilityPermission.isHidden = AXIsProcessTrusted()
        screenPermission.isEnabled = installed && !permissionRequestRunning
        accessibilityPermission.isEnabled = installed
        for (row, button) in zip(permissionRows.arrangedSubviews, [screenPermission!, accessibilityPermission!]) {
            row.isHidden = button.isHidden
        }
        // Global event access can be false when macOS grants access only to Safari.
        let ready = screenPermission.isHidden && accessibilityPermission.isHidden
        let needsPermissions = !ready
        permissionRows.isHidden = !needsPermissions || !installed
        dragHelp.isHidden = !needsPermissions || !installed
        startButton.isHidden = !ready || !installed
        startButton.isEnabled = installed && ready && !busy && !active
        status.isHidden = installed && ready
        if !active && !busy && !controls.isHidden {
            let size = installed && ready ? readySize : setupSize
            if window.contentMinSize != size {
                window.contentMinSize = size
                window.setContentSize(size)
                window.center()
            }
        }
        if !installed {
            status.stringValue = "Install first: drag Safari Window into Applications, then open that copy. Permissions are requested from the installed app."
        }
        if continueAfterPermissions && ready && !busy && !active {
            continueAfterPermissions = false
            start()
        }
    }
    func applicationDidBecomeActive(_ notification: Notification) { updatePermissionControls() }
    @objc func requestScreenPermission() {
        guard installed, !permissionRequestRunning else { return }
        continueAfterPermissions = true
        permissionRequestRunning = true
        updatePermissionControls()
        status.stringValue = "Requesting Screen Recording access…"
        Task { @MainActor in
            defer { permissionRequestRunning = false; updatePermissionControls() }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                screenAccessConfirmed = true
                updatePermissionControls()
                diagnostic("ScreenCaptureKit access succeeded; displays=\(content.displays.count)")
                status.stringValue = "Screen Recording is ready. Enable Accessibility to continue."
            } catch {
                diagnostic("ScreenCaptureKit permission request: \(error.localizedDescription)")
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                status.stringValue = "Screen Recording denied. In Settings use + to add /Applications/Fullscreen Window for Safari.app and enable it. Relaunch if macOS asks."
            }
        }
    }

    @objc func requestAccessibilityPermission() {
        guard installed else { return }
        continueAfterPermissions = true
        if AXIsProcessTrusted() {
            updatePermissionControls()
            status.stringValue = "Accessibility is enabled. Enable Screen Recording if needed, then click Start."
            return
        }
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        status.stringValue = "Enable Safari Window in Accessibility, then return here and click Start."
    }
    @objc func requestInputPermission() {
        guard installed else { return }
        continueAfterPermissions = false
        let allowed = CGRequestPostEventAccess()
        diagnostic("input posting permission granted=\(allowed)")
        if allowed {
            status.stringValue = "Mouse and keyboard access is ready."
        } else {
            let version = ProcessInfo.processInfo.operatingSystemVersion
            let splitSettings = version.majorVersion > 27 || (version.majorVersion == 27 && version.minorVersion >= 3)
            let pane = splitSettings ? "System & App Protection Override" : "Accessibility"
            status.stringValue = "In \(pane), select Fullscreen Window for Safari and allow it to control Safari. Then return and click Pin Safari in Fullscreen Window."
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                if !NSWorkspace.shared.open(url) {
                    status.stringValue = "Open System Settings → Privacy & Security → \(pane) and select Fullscreen Window for Safari."
                }
            }
        }
        updatePermissionControls()
    }
    @objc func permissionsHelp() {
        let alert = NSAlert()
        alert.messageText = "Allow Safari Window manually"
        alert.informativeText = "In System Settings → Privacy & Security, add Safari Window to Screen & System Audio Recording (Screen Recording on older macOS) and Accessibility. Relaunch this app if macOS asks. This app does not change those settings."
        alert.runModal()
    }
    @objc func start() {
        guard installed, !busy, !active else { return }
        guard AXIsProcessTrusted() else {
            updatePermissionControls()
            status.stringValue = "Allow the remaining permissions before pinning Safari."
            return
        }
        busy = true; startButton.isEnabled = false
        status.stringValue = "Opening Safari Window…"
        startTask = Task { @MainActor in
            do { try await setup() }
            catch { diagnostic("startup error: \(error.localizedDescription)"); await restore()
                if !(error is CancellationError) {
                    let alert = NSAlert()
                    alert.messageText = "Couldn’t pin Safari"
                    alert.informativeText = error.localizedDescription
                    alert.beginSheetModal(for: window, completionHandler: nil)
                }
            }
            busy = false; updatePermissionControls()
        }
    }
    var desiredViewerSize: CGSize {
        let available = window.screen?.visibleFrame.size ?? CGSize(width: 1200, height: 800)
        return CGSize(width: min(1200, available.width), height: min(800, available.height))
    }
    func setup() async throws {
        // Ask the capture API before moving Safari or creating any display.
        _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        screenAccessConfirmed = true; updatePermissionControls()
        try Task.checkCancellation()
        guard let safari = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").first else {
            throw Failure.message("Open the Safari window you want to pin.")
        }
        let lookup = NSAppleScript(source: """
            tell application "Safari"
                if (count of windows) = 0 then return 0
                set chosen to front window
                set miniaturized of chosen to false
                set index of chosen to 1
                activate
                return id of chosen
            end tell
            """)
        var lookupError: NSDictionary?
        let chosenID = lookup?.executeAndReturnError(&lookupError).int32Value ?? 0
        guard lookupError == nil, chosenID > 0 else {
            throw Failure.message(lookupError == nil ? "Open the Safari window you want to pin." : "Safari could not identify its front window. Check Safari access in System Settings → Privacy & Security → Automation.")
        }
        let app = AXUIElementCreateApplication(safari.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 2)
        var candidateWindow: AXUIElement?
        for attempt in 0..<25 {
            var windows = axValue(app, "AXWindows") as? [AXUIElement] ?? []
            for name in ["AXFocusedWindow", "AXMainWindow"] {
                if let value = axValue(app, name), CFGetTypeID(value) == AXUIElementGetTypeID() {
                    windows.append(value as! AXUIElement)
                }
            }
            for w in windows {
                var windowID: CGWindowID = 0
                guard _AXUIElementGetWindow(w, &windowID) == .success, windowID == UInt32(chosenID) else { continue }
                let role = axValue(w, "AXRole") as? String ?? "nil"
                let size = sizeOf(w)
                diagnostic("Safari candidate role=\(role) size=\(String(describing: size))")
                if role == "AXWindow", let size, size.width >= 500, size.height >= 300, pointOf(w) != nil {
                    candidateWindow = w; break
                }
            }
            if candidateWindow != nil { break }
            if attempt == 3 { RevealSpaceForWindow(UInt32(chosenID)) }
            if attempt == 8 {
                let script = NSAppleScript(source: """
                    tell application "Safari"
                        set chosen to window id \(chosenID)
                        set miniaturized of chosen to true
                        set miniaturized of chosen to false
                        set index of chosen to 1
                        activate
                    end tell
                    """)
                var error: NSDictionary?
                script?.executeAndReturnError(&error)
            }
            diagnostic("Safari window discovery attempt=\(attempt + 1) unavailable")
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        guard let target = candidateWindow else {
            throw Failure.message("Safari opened, but no browser window became available. Open a Safari window and try pinning again.")
        }
        if (axValue(target, "AXFullScreen") as? Bool) == true {
            try axSet(target, "AXFullScreen", kCFBooleanFalse)
            for _ in 0..<50 {
                try await Task.sleep(nanoseconds: 100_000_000)
                if (axValue(target, "AXFullScreen") as? Bool) == false { break }
            }
            guard (axValue(target, "AXFullScreen") as? Bool) == false else {
                throw Failure.message("Safari could not leave its current full-screen Space.")
            }
        }
        guard let pos = pointOf(target), let size = sizeOf(target) else {
            throw Failure.message("Safari’s window moved during setup. Try pinning again.")
        }
        safariApp = app; safariWindow = target; savedPosition = pos; savedSize = size
        diagnostic("starting; original Safari frame=\(pos) \(size)")
        originalDisplays = activeDisplays()
        status.stringValue = "Creating a temporary display…"
        let viewerSize = desiredViewerSize
        let aspect = viewerSize.width / max(viewerSize.height, 1)
        let minimumHeight = max(900, size.height + 120, (size.width + 80) / aspect)
        let virtualWidth = UInt32(ceil(minimumHeight * aspect / 2) * 2)
        let virtualHeight = UInt32(ceil(minimumHeight / 2) * 2)
        guard let virtual = SidebarVirtualDisplay(width: virtualWidth, height: virtualHeight) else { throw Failure.message("This macOS version refused to create a virtual display.") }
        display = virtual
        for _ in 0..<30 {
            if CGDisplayIsActive(virtual.displayID) != 0, activeDisplays()[virtual.displayID]?.width == CGFloat(virtualWidth) { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard CGDisplayIsActive(virtual.displayID) != 0, activeDisplays()[virtual.displayID] != nil else {
            throw Failure.message("The temporary display did not become active; Safari was not moved.")
        }
        let maxX = originalDisplays.values.map(\.maxX).max() ?? 0
        let desiredOrigin = CGPoint(x: maxX, y: 0)
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { throw Failure.message("Cannot begin temporary display arrangement.") }
        var arrangementOK = true
        for (id, rect) in originalDisplays {
            let code = CGConfigureDisplayOrigin(config, id, Int32(rect.minX), Int32(rect.minY))
            diagnostic("arrange physical \(id) result=\(code.rawValue)")
            if code != .success { arrangementOK = false }
        }
        let virtualCode = CGConfigureDisplayOrigin(config, virtual.displayID, Int32(desiredOrigin.x), 0)
        diagnostic("arrange virtual \(virtual.displayID) result=\(virtualCode.rawValue)")
        if virtualCode != .success { arrangementOK = false }
        guard arrangementOK else { CGCancelDisplayConfiguration(config); throw Failure.message("Cannot arrange the temporary display safely.") }
        let result = CGCompleteDisplayConfiguration(config, .forSession)
        diagnostic("display arrangement result=\(result.rawValue)")
        guard result == .success else { throw Failure.message("Temporary display arrangement failed (\(result.rawValue)).") }
        for _ in 0..<40 {
            let live = activeDisplays()
            if live[virtual.displayID]?.origin == desiredOrigin && originalDisplays.allSatisfy({ live[$0.key] == $0.value }) { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let live = activeDisplays()
        guard let initialBounds = live[virtual.displayID], initialBounds.origin == desiredOrigin,
              originalDisplays.allSatisfy({ live[$0.key] == $0.value }) else { throw Failure.message("macOS did not settle on the requested display layout; Safari was not moved.") }
        var bounds = initialBounds
        diagnostic("virtual display \(virtual.displayID) bounds=\(bounds)")
        canvas.displayBounds = bounds; canvas.targetPID = safari.processIdentifier
        func moveToVirtualDisplay() async throws {
            AXUIElementPerformAction(target, kAXRaiseAction as CFString)
            try axSet(target, "AXPosition", positionValue(CGPoint(x: bounds.minX + 40, y: bounds.minY + 60)))
            // A single AX geometry read can reflect the new position before
            // WindowServer has finished transferring the window between displays.
            var stableReads = 0
            for _ in 0..<40 {
                if let position = pointOf(target), let size = sizeOf(target),
                   bounds.contains(CGRect(origin: position, size: size)) {
                    stableReads += 1
                    if stableReads == 6 { return }
                } else {
                    stableReads = 0
                }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            throw Failure.message("Safari did not settle on the temporary display.")
        }
        try await moveToVirtualDisplay()
        try axSet(target, "AXFullScreen", kCFBooleanTrue)
        func waitForFullScreen() async throws -> Bool {
            for _ in 0..<80 {
                if (axValue(target, "AXFullScreen") as? Bool) == true,
                   let position = pointOf(target), let size = sizeOf(target),
                   bounds.contains(CGPoint(x: position.x + size.width / 2, y: position.y + size.height / 2)),
                   abs(size.width - bounds.width) < 4 {
                    return true
                }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            return false
        }
        var ready = try await waitForFullScreen()
        if !ready, (axValue(target, "AXFullScreen") as? Bool) == true,
           let position = pointOf(target), let size = sizeOf(target),
           !bounds.contains(CGPoint(x: position.x + size.width / 2, y: position.y + size.height / 2)) {
            diagnostic("Safari went full screen on a physical display; retrying on the temporary display")
            try axSet(target, "AXFullScreen", kCFBooleanFalse)
            for _ in 0..<80 {
                if (axValue(target, "AXFullScreen") as? Bool) == false { break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            if (axValue(target, "AXFullScreen") as? Bool) == false {
                try await moveToVirtualDisplay()
                try axSet(target, "AXFullScreen", kCFBooleanTrue)
                ready = try await waitForFullScreen()
            }
        }
        // Safari can accept the AX setter without starting the transition. Use its
        // full-screen button only if the same window is still entirely on our display.
        if !ready, (axValue(target, "AXFullScreen") as? Bool) == false,
           let position = pointOf(target), let size = sizeOf(target),
           bounds.contains(CGRect(origin: position, size: size)),
           let button = axValue(target, "AXFullScreenButton"),
           CFGetTypeID(button as CFTypeRef) == AXUIElementGetTypeID() {
            let result = AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString)
            diagnostic("fullscreen button fallback result=\(result.rawValue)")
            if result == .success { ready = try await waitForFullScreen() }
        }
        diagnostic("fullscreen verified=\(ready) actual=\(String(describing: pointOf(target))) \(String(describing: sizeOf(target)))")
        guard ready else { throw Failure.message("Safari couldn’t switch to full screen. Its window has been restored. Try again with a regular Safari window open.") }
        if let item = toolbarMenuItem(), let mark = axValue(item, "AXMenuItemMarkChar") as? String, !mark.isEmpty {
            if AXUIElementPerformAction(item, kAXPressAction as CFString) == .success { toolbarChanged = true }
        }
        // Once Safari is full screen, shrink the monitor to the actual desktop window size.
        // Safari then lays out the page at that size, rather than scaling a larger desktop.
        bounds = try await resizeDisplay(to: desiredViewerSize)
        canvas.displayBounds = bounds
        try Task.checkCancellation()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        try Task.checkCancellation()
        guard let source = content.displays.first(where: { $0.displayID == virtual.displayID }) else { throw Failure.message("The temporary display is missing from screen capture.") }
        // Target the captured Safari window as well as its process. The real
        // pointer is over the viewer, so WindowServer hit testing sees another window.
        canvas.pinnedWindow = target
        canvas.refreshInputWindow()
        guard canvas.targetWindowID != nil else {
            throw Failure.message("Safari’s full-screen window is unavailable for input. Try pinning it again.")
        }
        canvas.loggedInputRoutes.removeAll()
        diagnostic("capture input destination=\(canvas.targetWindowID ?? 0)")
        let configuration = SCStreamConfiguration()
        configuration.width = Int(bounds.width * 2); configuration.height = Int(bounds.height * 2)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        configuration.queueDepth = 3; configuration.showsCursor = false
        let stream = SCStream(filter: SCContentFilter(display: source, excludingWindows: []), configuration: configuration, delegate: self)
        self.stream = stream; frames.view = canvas
        receivedFrame = false
        frames.onFrame = { [weak self] in self?.receivedFrame = true }
        try stream.addStreamOutput(frames, type: .screen, sampleHandlerQueue: frameQueue)
        try await stream.startCapture()
        diagnostic("capture started")
        for _ in 0..<100 {
            if receivedFrame { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard receivedFrame else { throw Failure.message("Screen capture started but delivered no usable frame. Safari has been restored; see ~/Library/Logs/safari-window.log.") }
        diagnostic("first frame rendered")
        try Task.checkCancellation()
        controls.isHidden = true
        canvas.isHidden = false
        window.styleMask = [.nonactivatingPanel, .closable, .miniaturizable, .resizable]
        window.contentMinSize = NSSize(width: 640, height: 480)
        window.setContentSize(bounds.size)
        window.center()
        window.contentResizeIncrements = NSSize(width: 1, height: 1)
        active = true; canvas.inputEnabled = true; stopButton.isEnabled = true
        safari.activate(options: [])
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvas)
        status.stringValue = "Safari is full screen on the temporary display. Test clicks, scrolling and typing. ⌘. restores Safari. Input forwarding is experimental."
        let hover = SafariHover(window: target, app: app, bounds: bounds)
        self.hover = hover
        hover.onToolbar = { [weak self] visible in self?.setToolbarVisible(visible) }
        hover.onFailure = { [weak self] message in self?.lastFailure = message; self?.stop() }
        try hover.setLayout("Compact")
        pointerDisplayLink = canvas.displayLink(target: self, selector: #selector(displayDidRefresh(_:)))
        pointerDisplayLink?.add(to: .main, forMode: .common)
        if CommandLine.arguments.contains("--verify-session"), !verifiedSession {
            try await hover.verify(); verifiedSession = true
        }
        heartbeat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if NSRunningApplication(processIdentifier: self.canvas.targetPID) == nil { self.stop(); return }
                self.canvas.refreshInputWindow()
                if let target = self.safariWindow {
                    var role: CFTypeRef?
                    if AXUIElementCopyAttributeValue(target, kAXRoleAttribute as CFString, &role) == .invalidUIElement {
                        self.lastFailure = "Safari's browser window closed. The viewer has been restored."
                        self.stop()
                    }
                }
            }
        }
    }
    @objc func closeTabFromMenu() { _ = closePinnedTab() }

    func closePinnedTab() -> Bool {
        guard active else { return false }
        canvas.refreshInputWindow()
        guard let id = canvas.targetWindowID else { NSSound.beep(); return true }
        // Safari's fullscreen File menu can map Command-W to Close Window.
        // Address the tab object explicitly and never substitute the front window.
        let script = NSAppleScript(source: """
            tell application id "com.apple.Safari"
                set pinnedWindow to window id \(id)
                if (count of tabs of pinnedWindow) > 1 then
                    close current tab of pinnedWindow
                end if
            end tell
            """)
        var error: NSDictionary?
        script?.executeAndReturnError(&error)
        if let error {
            diagnostic("Safari close tab failed code=\(error[NSAppleScript.errorNumber] ?? 0)")
            let alert = NSAlert()
            alert.messageText = "Safari couldn’t close this tab."
            alert.informativeText = (error[NSAppleScript.errorNumber] as? Int) == -1743
                ? "Allow Fullscreen Window for Safari to control Safari in System Settings → Privacy & Security → Automation."
                : "The pinned Safari window is unavailable."
            if window.attachedSheet == nil { alert.beginSheetModal(for: window) }
        }
        return true
    }

    func safariMenuItem(_ app: AXUIElement, menuTitle: String, itemTitle: String) -> AXUIElement? {
        guard let rawBar = axValue(app, "AXMenuBar") else { return nil }
        let bar = rawBar as! AXUIElement
        let items = axValue(bar, "AXChildren") as? [AXUIElement] ?? []
        guard let viewMenu = items.first(where: { axValue($0, "AXTitle") as? String == menuTitle }) else { return nil }
        for menu in axValue(viewMenu, "AXChildren") as? [AXUIElement] ?? [] {
            for item in axValue(menu, "AXChildren") as? [AXUIElement] ?? [] {
                if axValue(item, "AXTitle") as? String == itemTitle { return item }
            }
        }
        return nil
    }

    func toolbarMenuItem() -> AXUIElement? {
        safariApp.flatMap { safariMenuItem($0, menuTitle: "View", itemTitle: "Always Show Toolbar in Full Screen") }
    }

    func setToolbarVisible(_ visible: Bool) {
        guard let item = toolbarMenuItem() else {
            diagnostic("viewer toolbar menu item unavailable")
            return
        }
        let checked = !(axValue(item, "AXMenuItemMarkChar") as? String ?? "").isEmpty
        if checked != visible {
            let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
            diagnostic("viewer toolbar requested visible=\(visible) result=\(result.rawValue)")
        }
    }
    func setViewerTitleBarVisible(_ visible: Bool) {
        guard window.styleMask.contains(.titled) != visible else { return }
        let frame = window.frame
        if visible {
            window.styleMask.insert(.titled)
        } else {
            window.styleMask.remove(.titled)
        }
        // Clip the bottom while the title bar is showing so Safari keeps its viewport.
        canvasBottom.constant = frame.height - window.contentRect(forFrameRect: frame).height
        window.setFrame(frame, display: true)
        window.contentView?.layoutSubtreeIfNeeded()
        window.makeFirstResponder(canvas)
    }

    private var nativePointer = false
    private var lastNativePoint: CGPoint?
    private var returnPoint: CGPoint?
    private var nativeAppWasActive = false

    private func desktopPoint(for source: CGPoint) -> CGPoint {
        let local = canvas.localPoint(for: source)
        let screen = window.convertPoint(toScreen: canvas.convert(local, to: nil))
        return CGPoint(x: screen.x, y: CGDisplayBounds(CGMainDisplayID()).height - screen.y)
    }

    private func returnPointer(at source: CGPoint) {
        let display = canvas.displayBounds
        guard nativePointer, !display.isEmpty else { return }
        nativePointer = false
        canvas.clearPointer()
        let clamped = CGPoint(x: min(max(source.x, display.minX), display.maxX - 1),
                              y: min(max(source.y, display.minY), display.maxY - 1))
        let point = desktopPoint(for: clamped)
        CGWarpMouseCursorPosition(point)
        returnPoint = point
        lastNativePoint = nil
    }

    private func trackNativePointer(_ hover: SafariHover) -> Bool {
        guard nativePointer, let point = CGEvent(source: nil)?.location else { return false }
        let display = canvas.displayBounds
        let inside = display.contains(point)
        let safariActive = NSWorkspace.shared.frontmostApplication?.processIdentifier == canvas.targetPID
        let switchedAway = nativeAppWasActive && !safariActive
        nativeAppWasActive = safariActive
        if !inside || !window.isVisible || window.isMiniaturized || switchedAway {
            returnPointer(at: point)
            return true
        }
        lastNativePoint = point
        canvas.drawPointer(at: point)
        if NSEvent.pressedMouseButtons == 0 {
            let atTop = point.y <= display.minY + 3
            if atTop || !display.insetBy(dx: 2, dy: 2).contains(point) {
                returnPointer(at: point)
                if atTop { setViewerTitleBarVisible(true) }
                return true
            }
            hover.tick(point, nearTop: point.y <= display.minY + 36)
        }
        return true
    }

    @objc private func displayDidRefresh(_ link: CADisplayLink) { hoverTick() }

    func hoverTick() {
        guard active, let hover else { return }
        if trackNativePointer(hover) { return }
        guard window.isVisible, !window.isMiniaturized else { return }
        let mouse = NSEvent.mouseLocation
        guard window.frame.contains(mouse) else {
            if NSEvent.pressedMouseButtons == 0 { setViewerTitleBarVisible(false) }
            hover.tick(nil)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastHitCheck > 0.04 {
            lastHitCheck = now
            viewerHit = NSWindow.windowNumber(at: mouse, belowWindowWithWindowNumber: 0) == window.windowNumber
        }
        if NSEvent.pressedMouseButtons == 0 {
            let distance = window.frame.maxY - mouse.y
            let threshold: CGFloat = window.styleMask.contains(.titled) ? canvasBottom.constant + 64 : 6
            setViewerTitleBarVisible(viewerHit && distance <= threshold)
        }
        let local = canvas.convert(window.convertPoint(fromScreen: mouse), from: nil)
        let nearTop = viewerHit && local.y <= canvas.bounds.minY + 36
        if NSEvent.pressedMouseButtons == 0 {
            let point: CGPoint?
            if nearTop {
                // The title bar is outside the capture. Map it to Safari's top edge.
                let x = min(max(local.x, canvas.imageRect.minX), canvas.imageRect.maxX - 1)
                point = canvas.imageRect.contains(local) ? canvas.mapped(local) :
                    canvas.mapped(CGPoint(x: x, y: canvas.imageRect.minY + 1))

            } else {
                point = viewerHit && canvas.imageRect.contains(local) ? canvas.mapped(local) : nil
            }
            if let point, canvas.imageRect.insetBy(dx: 4, dy: 4).contains(local),
               NSWindow.windowNumber(at: mouse, belowWindowWithWindowNumber: 0) == window.windowNumber,
               let current = CGEvent(source: nil)?.location {
                if let returned = returnPoint, hypot(current.x - returned.x, current.y - returned.y) < 6 {
                    hover.tick(point, nearTop: nearTop)
                    return
                }
                returnPoint = nil
                if CGWarpMouseCursorPosition(point) == .success {
                    // The viewer may have been raised from the Dock. Prepare
                    // Safari as the mouse enters, before the first button-down.
                    if let safari = NSRunningApplication(processIdentifier: canvas.targetPID), !safari.isActive {
                        NSApp.yieldActivation(to: safari)
                        safari.activate(options: [])
                    }
                    canvas.drawPointer(at: point)
                    nativePointer = true
                    lastNativePoint = point
                    nativeAppWasActive = NSWorkspace.shared.frontmostApplication?.processIdentifier == canvas.targetPID
                }
            }
            hover.tick(point, nearTop: nearTop)
        }
    }
    func viewportSize(_ size: CGSize) -> CGSize {
        CGSize(width: min(4096, max(640, size.width.rounded())), height: min(4096, max(480, size.height.rounded())))
    }
    func resizeDisplay(to size: CGSize) async throws -> CGRect {
        try Task.checkCancellation()
        guard let display else { throw Failure.message("The temporary display is unavailable.") }
        let requested = viewportSize(size)
        let previous = CGDisplayBounds(display.displayID)
        guard display.resize(toWidth: UInt32(requested.width), height: UInt32(requested.height)) else {
            throw Failure.message("macOS refused the new viewer resolution.")
        }
        for _ in 0..<60 {
            let bounds = CGDisplayBounds(display.displayID)
            if bounds.size == requested, CGDisplayIsActive(display.displayID) != 0 {
                let live = activeDisplays()
                guard originalDisplays.allSatisfy({ live[$0.key] == $0.value }), bounds.origin == previous.origin else {
                    throw Failure.message("Display resizing changed the monitor arrangement; restoring Safari.")
                }
                diagnostic("viewport size=\(requested) pixels=\(CGDisplayPixelsWide(display.displayID))x\(CGDisplayPixelsHigh(display.displayID))")
                return bounds
            }
            try await Task.sleep(nanoseconds: 33_000_000)
        }
        throw Failure.message("The virtual display did not adopt the viewer's resolution.")
    }
    func windowDidResize(_ notification: Notification) {
        guard active, !busy, resizeTask == nil, viewportSize(canvas.bounds.size) != canvas.displayBounds.size else { return }
        resizeTask = Task { @MainActor [self] in
            defer { resizeTask = nil }
            do {
                try await Task.sleep(nanoseconds: 50_000_000)
                guard active, let stream else { return }
                hover?.testing = true
                let bounds = try await resizeDisplay(to: canvas.bounds.size)
                let configuration = SCStreamConfiguration()
                configuration.width = Int(bounds.width * 2); configuration.height = Int(bounds.height * 2)
                configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
                configuration.queueDepth = 3; configuration.showsCursor = false
                try await stream.updateConfiguration(configuration)
                try Task.checkCancellation()
                canvas.displayBounds = bounds
                hover?.bounds = bounds; hover?.testing = false
                // If the user kept resizing while macOS applied the mode, pick up the latest dimensions.
                DispatchQueue.main.async { [weak self] in self?.windowDidResize(notification) }
            } catch is CancellationError {
            } catch {
                diagnostic("resize error: \(error.localizedDescription)")
                lastFailure = error.localizedDescription
                resizeTask = nil
                stop()
            }
        }
    }
    @objc func stop() {
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            await restore()
            status.stringValue = lastFailure ?? "Safari restored. The temporary display has been removed."
            lastFailure = nil
            busy = false; startButton.isEnabled = true
        }
    }
    func restore() async {
        if let lastNativePoint { returnPointer(at: lastNativePoint) }
        returnPoint = nil
        active = false
        resizeTask?.cancel(); resizeTask = nil
        pointerDisplayLink?.invalidate(); pointerDisplayLink = nil
        hover?.stop(); hover = nil
        heartbeat?.invalidate(); heartbeat = nil
        canvas.releaseButtons(); canvas.inputEnabled = false
        frames.onFrame = nil
        if let stream { try? await stream.stopCapture() }; stream = nil
        if let target = safariWindow {
            if toolbarChanged, let item = toolbarMenuItem() { AXUIElementPerformAction(item, kAXPressAction as CFString) }
            toolbarChanged = false
            try? axSet(target, "AXFullScreen", kCFBooleanFalse)
            for _ in 0..<60 {
                if (axValue(target, "AXFullScreen") as? Bool) != true { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            // Move off the virtual monitor before restoring a size that may exceed it.
            try? axSet(target, "AXPosition", positionValue(savedPosition))
            try? axSet(target, "AXSize", sizeValue(savedSize))
            try? axSet(target, "AXPosition", positionValue(savedPosition))
        }
        safariWindow = nil; safariApp = nil
        display = nil; originalDisplays = [:]; active = false; stopButton.isEnabled = false; canvas.layer?.contents = nil
        window.contentResizeIncrements = NSSize(width: 1, height: 1)
        canvasBottom.constant = 0
        window.styleMask = [.nonactivatingPanel, .titled, .closable, .miniaturizable]
        window.contentMinSize = setupSize
        window.setContentSize(setupSize)
        window.center()
        canvas.isHidden = true
        controls.isHidden = false
        updatePermissionControls()
    }
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.active else { return }
            self.lastFailure = "Capture stopped: \(error.localizedDescription)"; self.stop()
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { NSApp.terminate(nil); return false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationReady { return .terminateNow }
        guard !closing else { return .terminateCancel }
        closing = true
        permissionTimer?.invalidate(); permissionTimer = nil
        startTask?.cancel()
        Task { @MainActor in
            await startTask?.value
            await restore()
            terminationReady = true
            NSApp.terminate(nil)
        }
        // Return to the event loop so asynchronous restoration can run.
        return .terminateCancel
    }

    // A nonactivating viewer can receive an entire mouse sequence while
    // Safari is frontmost. Only session teardown should synthesize button-ups.
}
