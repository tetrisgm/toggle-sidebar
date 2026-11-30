import Cocoa
import ScreenCaptureKit
import CoreMedia
import CoreVideo

// Prototype: the virtual display is process-owned and disappears on exit.
// No launch job, security preference, or persistent display profile is installed.
func axValue(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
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
    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, buffer.isValid, let pixel = buffer.imageBuffer else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]
        guard attachments?.first?[.status] as? Int == SCFrameStatus.complete.rawValue else { return }
        let image = CIImage(cvPixelBuffer: pixel)
        guard let cg = context.createCGImage(image, from: image.extent) else { return }
        DispatchQueue.main.async { [weak self] in self?.view?.layer?.contents = cg }
    }
    private let context = CIContext(options: [.cacheIntermediates: false])
}

final class ViewerWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
final class SafariView: NSView {
    var targetPID: pid_t = 0
    var displayBounds = CGRect.zero
    var inputEnabled = false
    var buttons = Set<CGMouseButton.RawValue>()
    override var acceptsFirstResponder: Bool { true }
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
    func postMouse(_ event: NSEvent, _ type: CGEventType, _ button: CGMouseButton) {
        guard inputEnabled else { return }
        let local = convert(event.locationInWindow, from: nil)
        guard imageRect.contains(local) || !buttons.isEmpty else { return }
        let point = mapped(local)
        guard let cg = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return }
        cg.flags = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
        cg.setIntegerValueField(.mouseEventClickState, value: Int64(event.clickCount))
        cg.postToPid(targetPID)
    }
    override func mouseMoved(with e: NSEvent) { postMouse(e, .mouseMoved, .left) }
    override func mouseDown(with e: NSEvent) {
        if e.modifierFlags.contains([.command, .option]) { window?.performDrag(with: e); return }
        guard inputEnabled, imageRect.contains(convert(e.locationInWindow, from: nil)) else { return }
        window?.makeFirstResponder(self); buttons.insert(CGMouseButton.left.rawValue); postMouse(e, .leftMouseDown, .left)
    }
    override func mouseUp(with e: NSEvent) { postMouse(e, .leftMouseUp, .left); buttons.remove(CGMouseButton.left.rawValue) }
    override func mouseDragged(with e: NSEvent) { postMouse(e, .leftMouseDragged, .left) }
    override func rightMouseDown(with e: NSEvent) { buttons.insert(CGMouseButton.right.rawValue); postMouse(e, .rightMouseDown, .right) }
    override func rightMouseUp(with e: NSEvent) { postMouse(e, .rightMouseUp, .right); buttons.remove(CGMouseButton.right.rawValue) }
    override func rightMouseDragged(with e: NSEvent) { postMouse(e, .rightMouseDragged, .right) }
    override func otherMouseDown(with e: NSEvent) { buttons.insert(CGMouseButton.center.rawValue); postMouse(e, .otherMouseDown, .center) }
    override func otherMouseUp(with e: NSEvent) { postMouse(e, .otherMouseUp, .center); buttons.remove(CGMouseButton.center.rawValue) }
    override func otherMouseDragged(with e: NSEvent) { postMouse(e, .otherMouseDragged, .center) }
    override func scrollWheel(with e: NSEvent) {
        guard inputEnabled else { return }
        // Preserve precise scrolling, momentum and phase from the original event.
        guard let cg = e.cgEvent?.copy() else { return }
        let local = convert(e.locationInWindow, from: nil)
        guard imageRect.contains(local) else { return }
        cg.location = mapped(local)
        cg.postToPid(targetPID)
    }
    override func keyDown(with e: NSEvent) { forwardKey(e) }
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
        guard targetPID != 0 else { return }
        for raw in buttons {
            let button = CGMouseButton(rawValue: raw) ?? .left
            let type: CGEventType = button == .left ? .leftMouseUp : button == .right ? .rightMouseUp : .otherMouseUp
            CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: displayBounds.origin, mouseButton: button)?.postToPid(targetPID)
        }
        buttons.removeAll()
    }
}

@MainActor final class App: NSObject, NSApplicationDelegate, NSWindowDelegate, SCStreamDelegate {
    var window: NSWindow!
    var controls: NSStackView!
    var canvasTop: NSLayoutConstraint!
    var startTask: Task<Void, Never>?
    var signalSources: [DispatchSourceSignal] = []
    let status = NSTextField(wrappingLabelWithString: "")
    let startButton = NSButton(title: "Start Safari Window", target: nil, action: nil)
    let stopButton = NSButton(title: "Restore Safari", target: nil, action: nil)
    let canvas = SafariView()
    let frames = Frames()
    var display: SidebarVirtualDisplay?
    var stream: SCStream?
    var safariWindow: AXUIElement?
    var safariApp: AXUIElement?
    var savedPosition = CGPoint.zero
    var savedSize = CGSize.zero
    var toolbarChanged = false
    var busy = false
    var closing = false
    var terminationReady = false
    var active = false
    var heartbeat: Timer?
    let frameQueue = DispatchQueue(label: "safari-window.frames", qos: .userInteractive)

    func applicationDidFinishLaunching(_ note: Notification) {
        window = ViewerWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Safari Window — Prototype"
        window.minSize = NSSize(width: 640, height: 480)
        window.delegate = self
        window.acceptsMouseMovedEvents = true
        window.isReleasedWhenClosed = false
        window.center()
        let content = window.contentView!
        let screenPermission = NSButton(title: "Enable Screen Recording", target: self, action: #selector(requestScreenPermission))
        let accessibilityPermission = NSButton(title: "Enable Accessibility", target: self, action: #selector(requestAccessibilityPermission))
        startButton.target = self; startButton.action = #selector(start)
        stopButton.target = self; stopButton.action = #selector(stop); stopButton.isEnabled = false
        controls = NSStackView(views: [startButton, stopButton, screenPermission, accessibilityPermission])
        controls.spacing = 12
        status.stringValue = "Use the permission buttons below if needed, then click Start with a normal Safari window open. ⌘. restores Safari; ⌘Q quits."
        status.maximumNumberOfLines = 3
        canvas.wantsLayer = true; canvas.layer?.backgroundColor = NSColor.black.cgColor
        canvas.layer?.contentsGravity = .resizeAspect
        canvasTop = canvas.topAnchor.constraint(equalTo: content.topAnchor, constant: 105)
        for view in [controls!, status, canvas] { view.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(view) }
        NSLayoutConstraint.activate([
            controls.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12), controls.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12), status.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12), status.topAnchor.constraint(equalTo: controls.bottomAnchor, constant: 8),
            canvas.leadingAnchor.constraint(equalTo: content.leadingAnchor), canvas.trailingAnchor.constraint(equalTo: content.trailingAnchor), canvasTop, canvas.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])
        let menu = NSMenu()
        let item = NSMenuItem(); menu.addItem(item)
        let appMenu = NSMenu(); item.submenu = appMenu
        let restore = NSMenuItem(title: "Restore Safari", action: #selector(stop), keyEquivalent: "."); restore.target = self; appMenu.addItem(restore)
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Quit Safari Window", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        NSApp.mainMenu = menu
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume(); signalSources.append(source)
        }
    }
    @objc func requestScreenPermission() {
        if CGPreflightScreenCaptureAccess() {
            status.stringValue = "Screen Recording is enabled. Enable Accessibility if needed, then click Start."
            return
        }
        CGRequestScreenCaptureAccess()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        status.stringValue = "Enable Safari Window in Screen Recording. If macOS asks, quit and reopen this app, then click Start."
    }
    @objc func requestAccessibilityPermission() {
        if AXIsProcessTrusted() {
            status.stringValue = "Accessibility is enabled. Enable Screen Recording if needed, then click Start."
            return
        }
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        status.stringValue = "Enable Safari Window in Accessibility, then return here and click Start."
    }
    @objc func permissionsHelp() {
        let alert = NSAlert()
        alert.messageText = "Allow Safari Window manually"
        alert.informativeText = "In System Settings → Privacy & Security, add Safari Window to Screen & System Audio Recording (Screen Recording on older macOS) and Accessibility. Relaunch this app if macOS asks. This app does not change those settings."
        alert.runModal()
    }
    @objc func start() {
        guard !busy, !active else { return }
        guard CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else {
            status.stringValue = "Permission needed. Click Enable Screen Recording and Enable Accessibility, approve the macOS prompts, then click Start again."
            return
        }
        busy = true; startButton.isEnabled = false
        startTask = Task { @MainActor in
            do { try await setup() }
            catch { await restore(); status.stringValue = error.localizedDescription }
            busy = false; startButton.isEnabled = !active
        }
    }
    func setup() async throws {
        guard let safari = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").first else { throw Failure.message("Open Safari with a normal window first.") }
        let app = AXUIElementCreateApplication(safari.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 2)
        let windows = axValue(app, "AXWindows") as? [AXUIElement] ?? []
        guard let target = windows.first(where: { (sizeOf($0)?.width ?? 0) >= 500 && (sizeOf($0)?.height ?? 0) >= 300 }),
              let pos = pointOf(target), let size = sizeOf(target) else { throw Failure.message("No normal Safari browser window found.") }
        guard (axValue(target, "AXFullScreen") as? Bool) != true else { throw Failure.message("Exit Safari full screen before starting; the wrapper restores a normal window.") }
        safariApp = app; safariWindow = target; savedPosition = pos; savedSize = size
        status.stringValue = "Creating a temporary display…"
        guard let virtual = SidebarVirtualDisplay(width: 1440, height: 900) else { throw Failure.message("This macOS version refused to create a virtual display.") }
        display = virtual
        // Keep the temporary monitor separate from the two existing monitor layouts.
        var existing = [CGDirectDisplayID](repeating: 0, count: 32); var count: UInt32 = 0
        CGGetActiveDisplayList(32, &existing, &count)
        let maxX = existing.prefix(Int(count)).filter { $0 != virtual.displayID }.map { CGDisplayBounds($0).maxX }.max() ?? 0
        var config: CGDisplayConfigRef?
        if CGBeginDisplayConfiguration(&config) == .success, let config {
            CGConfigureDisplayOrigin(config, virtual.displayID, Int32(maxX + 100), 0)
            CGCompleteDisplayConfiguration(config, .forSession)
        }
        for _ in 0..<30 {
            if CGDisplayIsOnline(virtual.displayID) != 0 { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let bounds = CGDisplayBounds(virtual.displayID)
        guard bounds.width > 0 else { throw Failure.message("The virtual display did not become ready.") }
        canvas.displayBounds = bounds; canvas.targetPID = safari.processIdentifier
        try axSet(target, "AXPosition", positionValue(CGPoint(x: bounds.minX + 40, y: bounds.minY + 60)))
        try axSet(target, "AXSize", sizeValue(CGSize(width: 1280, height: 780)))
        // Let the window server associate the moved window with the new monitor.
        try await Task.sleep(nanoseconds: 200_000_000)
        try axSet(target, "AXFullScreen", kCFBooleanTrue)
        var ready = false
        for _ in 0..<60 {
            if (axValue(target, "AXFullScreen") as? Bool) == true { ready = true; break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard ready else { throw Failure.message("Safari did not enter full screen on the virtual display.") }
        // Toggle only this Safari preference if it was checked, and restore it on exit.
        if let item = toolbarMenuItem(), let mark = axValue(item, "AXMenuItemMarkChar") as? String, !mark.isEmpty {
            if AXUIElementPerformAction(item, kAXPressAction as CFString) == .success { toolbarChanged = true }
        }
        try Task.checkCancellation()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        try Task.checkCancellation()
        guard let source = content.displays.first(where: { $0.displayID == virtual.displayID }) else { throw Failure.message("The temporary display is missing from screen capture.") }
        let configuration = SCStreamConfiguration()
        configuration.width = 1440; configuration.height = 900
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        configuration.queueDepth = 3; configuration.showsCursor = false
        let stream = SCStream(filter: SCContentFilter(display: source, excludingWindows: []), configuration: configuration, delegate: self)
        self.stream = stream; frames.view = canvas
        try stream.addStreamOutput(frames, type: .screen, sampleHandlerQueue: frameQueue)
        try await stream.startCapture()
        try Task.checkCancellation()
        controls.isHidden = true; status.isHidden = true; canvasTop.constant = 0
        window.styleMask = [.borderless, .resizable]
        active = true; canvas.inputEnabled = true; stopButton.isEnabled = true
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); window.makeFirstResponder(canvas)
        status.stringValue = "Safari is full screen on the temporary display. Test clicks, scrolling and typing. ⌘. restores Safari. Input forwarding is experimental."
        heartbeat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, NSRunningApplication(processIdentifier: self.canvas.targetPID) == nil else { return }
                self.stop()
            }
        }
    }
    func toolbarMenuItem() -> AXUIElement? {
        guard let app = safariApp, let bar = axValue(app, "AXMenuBar") else { return nil }
        func search(_ element: AXUIElement, _ depth: Int) -> AXUIElement? {
            if axValue(element, "AXTitle") as? String == "Always Show Toolbar in Full Screen" { return element }
            guard depth > 0 else { return nil }
            for child in axValue(element, "AXChildren") as? [AXUIElement] ?? [] {
                if let found = search(child, depth - 1) { return found }
            }
            return nil
        }
        return search(bar as! AXUIElement, 4)
    }
    @objc func stop() {
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            await restore()
            status.stringValue = "Safari restored. The temporary display has been removed."
            busy = false; startButton.isEnabled = true
        }
    }
    func restore() async {
        heartbeat?.invalidate(); heartbeat = nil
        canvas.releaseButtons(); canvas.inputEnabled = false
        if let stream { try? await stream.stopCapture() }; stream = nil
        if let target = safariWindow {
            if toolbarChanged, let item = toolbarMenuItem() { AXUIElementPerformAction(item, kAXPressAction as CFString) }
            toolbarChanged = false
            try? axSet(target, "AXFullScreen", kCFBooleanFalse)
            for _ in 0..<60 {
                if (axValue(target, "AXFullScreen") as? Bool) != true { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            try? axSet(target, "AXSize", sizeValue(savedSize))
            try? axSet(target, "AXPosition", positionValue(savedPosition))
        }
        safariWindow = nil; safariApp = nil
        display = nil; active = false; stopButton.isEnabled = false; canvas.layer?.contents = nil
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        controls.isHidden = false; status.isHidden = false; canvasTop.constant = 105
    }
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.active else { return }
            self.stop(); self.status.stringValue = "Capture stopped: \(error.localizedDescription)"
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { NSApp.terminate(nil); return false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationReady { return .terminateNow }
        guard !closing else { return .terminateCancel }
        closing = true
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

    func applicationDidResignActive(_ notification: Notification) { canvas.releaseButtons() }
}

if CommandLine.arguments.contains("--self-test-display") {
    let before = Set(NSScreen.screens.map { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! NSNumber).uint32Value })
    autoreleasepool {
        let display = SidebarVirtualDisplay(width: 1440, height: 900)
        precondition(display != nil, "virtual display creation failed")
        precondition(CGDisplayIsOnline(display!.displayID) != 0, "virtual display is offline")
        print("PASS: temporary display online, 1440×900")
    }
    Thread.sleep(forTimeInterval: 1)
    var ids = [CGDirectDisplayID](repeating: 0, count: 32); var count: UInt32 = 0
    CGGetActiveDisplayList(32, &ids, &count)
    precondition(Set(ids.prefix(Int(count))) == before, "display cleanup failed")
    print("PASS: original display set restored")
} else if CommandLine.arguments.contains("--self-test-mapping") {
    MainActor.assumeIsolated {
        let view = SafariView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        view.displayBounds = CGRect(x: 3000, y: 0, width: 1440, height: 900)
        let rect = view.imageRect
        precondition(rect == CGRect(x: 0, y: 25, width: 1200, height: 750))
        precondition(view.mapped(rect.origin) == CGPoint(x: 3000, y: 0))
        precondition(view.mapped(CGPoint(x: 600, y: 400)) == CGPoint(x: 3720, y: 450))
        precondition(view.mapped(CGPoint(x: rect.maxX, y: rect.maxY)) == CGPoint(x: 4440, y: 900))
        print("PASS: letterboxing, display offset, corners and centre map correctly")
    }
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = App()
        app.setActivationPolicy(.regular); app.delegate = delegate; app.run()
    }
}
