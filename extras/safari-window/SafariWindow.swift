import ServiceManagement
import Cocoa
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import VideoToolbox
import Metal
import QuartzCore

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

// Both capture backends supply BGRA IOSurfaces. Wrap the surface as a texture
// and copy on the GPU. The producer owns the source until the command finishes.
final class MetalPresenter {
    let layer = CAMetalLayer()
    let device: MTLDevice
    let commands: MTLCommandQueue
    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let commands = device.makeCommandQueue() else { return nil }
        self.device = device
        self.commands = commands
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false
        layer.maximumDrawableCount = 2
        layer.contentsGravity = .resize
        layer.isOpaque = true
    }
    func submit(_ pixel: CVPixelBuffer, completion: @escaping (Bool) -> Void) -> Bool {
        guard CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_32BGRA,
              let surface = CVPixelBufferGetIOSurface(pixel)?.takeUnretainedValue() else { return false }
        let w = CVPixelBufferGetWidth(pixel), h = CVPixelBufferGetHeight(pixel)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        desc.storageMode = .shared
        guard let source = device.makeTexture(descriptor: desc, iosurface: surface, plane: 0) else { return false }
        let size = CGSize(width: w, height: h)
        if layer.drawableSize != size { layer.drawableSize = size }
        let space = CVImageBufferGetColorSpace(pixel)?.takeUnretainedValue() ?? CGColorSpace(name: CGColorSpace.sRGB)
        if layer.colorspace != space { layer.colorspace = space }
        guard let drawable = layer.nextDrawable(), drawable.texture.width == w, drawable.texture.height == h,
              let cmd = commands.makeCommandBuffer(), let blit = cmd.makeBlitCommandEncoder() else { return false }
        blit.copy(from: source, to: drawable.texture)
        blit.endEncoding()
        cmd.present(drawable)
        cmd.addCompletedHandler { result in withExtendedLifetime(pixel) { completion(result.status == .completed) } }
        cmd.commit()
        return true
    }
}

// The stream renders on its own queue; only layer assignment goes to the main queue.
final class Frames: NSObject, SCStreamOutput {
    weak var view: SafariView?
    var onFrame: (() -> Void)?
    private var samples = 0
    // Producer state is confined to the serial capture callback queue.
    private let queue: DispatchQueue
    private var awaitingPresentation = false
    private var newestPixel: CVPixelBuffer?
    private var metalNotificationPending = false
    let metal: MetalPresenter?
    init(queue: DispatchQueue, metal: MetalPresenter?) { self.queue = queue; self.metal = metal }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        samples += 1
        if samples <= 3 { diagnostic("sample \(samples) valid=\(buffer.isValid) image=\(buffer.imageBuffer != nil)") }
        guard type == .screen, buffer.isValid, let pixel = buffer.imageBuffer else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]
        guard attachments?.first?[.status] as? Int == SCFrameStatus.complete.rawValue else { return }
        present(pixel)
    }
    func present(_ pixel: CVPixelBuffer) {
        dispatchPrecondition(condition: .onQueue(queue))
        if awaitingPresentation {
            newestPixel = pixel
            return
        }
        awaitingPresentation = true
        if let metal, metal.submit(pixel, completion: { [weak self] success in
            guard let self else { return }
            self.queue.async {
                if success {
                    // Metal presents independently of AppKit. Keep accepting frames
                    // even while the main thread is updating Safari controls.
                    if !self.metalNotificationPending {
                        self.metalNotificationPending = true
                        self.finish(nil)
                    }
                    self.drain()
                } else {
                    self.presentImage(pixel)
                }
            }
        }) { return }
        presentImage(pixel)
    }
    private func presentImage(_ pixel: CVPixelBuffer) {
        var image: CGImage?
        if VTCreateCGImageFromCVPixelBuffer(pixel, options: nil, imageOut: &image) == noErr, let image {
            finish(image)
        } else { drain() }
    }
    private func drain() {
        awaitingPresentation = false
        if let pixel = newestPixel { newestPixel = nil; present(pixel) }
    }
    private var reportedBackend: Bool?
    private func finish(_ fallback: CGImage?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let view {
                let gpu = fallback == nil
                if reportedBackend != gpu {
                    diagnostic(gpu ? "Metal frame presented" : "CGImage fallback frame presented")
                    reportedBackend = gpu
                }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                if let fallback { view.captureLayer.contents = fallback }
                else if view.captureLayer.contents != nil { view.captureLayer.contents = nil }
                if let layer = metal?.layer, layer.isHidden == gpu { layer.isHidden = !gpu }
                CATransaction.commit()
                onFrame?()
            }
            queue.async {
                if fallback == nil { self.metalNotificationPending = false }
                else { self.drain() }
            }
        }
    }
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
// Drive rendering and hit testing from the same sampled position.
struct RevealSlide {
    private var start: CGFloat = 0
    private var began: TimeInterval = 0
    private(set) var target: CGFloat = 0
    func value(at time: TimeInterval) -> CGFloat {
        let t = CGFloat(min(1, max(0, (time - began) / 0.18)))
        return start + (target - start) * t * t * (3 - 2 * t)
    }
    mutating func move(to end: CGFloat, at time: TimeInterval) {
        guard target != end else { return }
        start = value(at: time)
        began = time
        target = end
    }
}

final class SlidingTitleBar: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit is NSTextField ? self : hit
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.zoom(nil)
        } else {
            window?.performDrag(with: event)
        }
    }
}

final class SafariView: NSView {
    var targetPID: pid_t = 0
    var targetWindowID: CGWindowID?
    var loggedInputRoutes = Set<CGEventType.RawValue>()
    var displayBounds = CGRect.zero { didSet { updateCrop() } }
    var pageInset: CGFloat?
    var chromeBottom: CGFloat = 0
    var menuHeight: CGFloat = 0
    var addressEditing = false
    var ignoreAddressFocus = false
    var showsToolbar = false
    var toolbarProgress: CGFloat = 0
    var titleOffset: CGFloat = 0
    var sourceRect: CGRect {
        let inset = min(pageInset ?? chromeBottom, max(0, displayBounds.height - 1))
        return CGRect(x: displayBounds.minX, y: displayBounds.minY + (inset - toolbarProgress * (inset - min(menuHeight, inset))),
                      width: displayBounds.width, height: displayBounds.height - inset)
    }
    var panelWidth: CGFloat = 0 { didSet { updateCrop() } }
    let captureLayer = CALayer()
    let metal = MetalPresenter()
    override func layout() {
        super.layout()
        updateCrop()
    }
    func updateCrop() {
        guard displayBounds.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        captureLayer.frame = imageRect
        if let layer = metal?.layer {
            let scale = imageRect.height / sourceRect.height
            layer.frame = CGRect(x: 0, y: -(sourceRect.minY - displayBounds.minY) * scale,
                                 width: imageRect.width, height: displayBounds.height * scale)
        }
        captureLayer.contentsRect = CGRect(x: 0, y: (sourceRect.minY - displayBounds.minY) / displayBounds.height,
                                     width: 1, height: sourceRect.height / displayBounds.height)
        CATransaction.commit()
    }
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
        guard sourceRect.width > 0, sourceRect.height > 0 else { return .zero }
        let scale = min(bounds.width / sourceRect.width, bounds.height / sourceRect.height)
        let size = CGSize(width: sourceRect.width * scale, height: sourceRect.height * scale)
        return CGRect(x: panelWidth, y: titleOffset + (bounds.height - size.height) / 2, width: size.width, height: size.height)
    }
    func mapped(_ point: NSPoint) -> CGPoint {
        let rect = imageRect
        return CGPoint(x: sourceRect.minX + (point.x - rect.minX) / max(rect.width, 1) * sourceRect.width,
                       y: sourceRect.minY + (point.y - rect.minY) / max(rect.height, 1) * sourceRect.height)
    }
    var pinnedWindow: AXUIElement?
    func refreshInputWindow() {
        var id: CGWindowID = 0
        if let pinnedWindow, _AXUIElementGetWindow(pinnedWindow, &id) == .success, id != 0 { targetWindowID = id }
    }
    struct WindowDestination {
        let id: CGWindowID
        let bounds: CGRect
    }
    private var pressedOverlay: WindowDestination?
    func overlay(at point: CGPoint, windows: [[String: Any]]) -> WindowDestination? {
        guard displayBounds.contains(point), let targetWindowID else { return nil }
        for window in windows {
            guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == targetPID,
                  let id = (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { continue }
            if id == targetWindowID { break }
            guard let values = window[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: values as CFDictionary),
                  bounds.contains(point), displayBounds.contains(bounds),
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { continue }
            return WindowDestination(id: id, bounds: bounds)
        }
        return nil
    }
    func postPointerEvent(_ event: CGEvent, at point: CGPoint) {
        guard targetWindowID != nil else { return }
        event.location = point
        if let targetWindowID {
            let leftSequence = [.leftMouseDown, .leftMouseDragged, .leftMouseUp].contains(event.type)
            let destination = (leftSequence ? pressedOverlay : nil) ?? WindowDestination(id: targetWindowID, bounds: displayBounds)
            // WindowServer field 51 identifies the receiving window. The hit-test
            // fields alone leave Safari using the viewer’s local coordinates.
            event.setIntegerValueField(CGEventField(rawValue: 51)!, value: Int64(destination.id))
            CGEventSetWindowLocation(event, CGPoint(x: point.x - destination.bounds.minX, y: point.y - destination.bounds.minY))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(destination.id))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(destination.id))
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
    private var cursorLookupPending = false
    private var lastCursorPoint: CGPoint?
    private var lastCursorLookup: TimeInterval = 0
    func updateHoverCursor(at point: CGPoint?) {
        guard let point else { lastCursorPoint = nil; return }
        let now = ProcessInfo.processInfo.systemUptime
        guard !cursorLookupPending, point != lastCursorPoint || now - lastCursorLookup > 0.5,
              now - lastCursorLookup > 0.045 else { return }
        lastCursorPoint = point
        lastCursorLookup = now
        cursorLookupPending = true
        let pid = targetPID
        DispatchQueue.global(qos: .userInitiated).async {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.1)
            var element: AXUIElement?
            AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &element)
            var role = ""
            for _ in 0..<4 {
                guard let current = element else { break }
                role = axValue(current, "AXRole") as? String ?? ""
                if ["AXLink", "AXButton", "AXTextField", "AXTextArea", "AXWebArea"].contains(role) { break }
                guard let parent = axValue(current, "AXParent") else { break }
                element = (parent as! AXUIElement)
            }
            let cursorRole = role
            DispatchQueue.main.async {
                self.cursorLookupPending = false
                guard self.inputEnabled, let window = self.window, window.isKeyWindow,
                      self.imageRect.contains(self.convert(window.mouseLocationOutsideOfEventStream, from: nil)) else { return }
                switch cursorRole {
                case "AXLink": NSCursor.pointingHand.set()
                case "AXTextField", "AXTextArea": NSCursor.iBeam.set()
                default: NSCursor.arrow.set()
                }
            }
        }
    }
    override func mouseMoved(with e: NSEvent) {
        let local = convert(e.locationInWindow, from: nil)
        // The viewer handles edge dwell. Forwarding a move at Safari’s own
        // fullscreen hot edge can also reveal its native sidebar.
        if imageRect.contains(local), mapped(local).x - displayBounds.minX < 8 { return }
        postMouse(e, .mouseMoved, .left)
    }
    private var pendingDown: NSEvent?
    private var pendingPoint = CGPoint.zero

    // AX hit-testing can time out while WebKit exposes a newly selected page.
    // Retry only the read. Repeating a press could activate the control twice.
    private func clickableElement(at point: CGPoint) -> AXUIElement? {
        let app = AXUIElementCreateApplication(targetPID)
        AXUIElementSetMessagingTimeout(app, 0.35)
        var element: AXUIElement?
        var result = AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &element)
        if result == .cannotComplete {
            result = AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &element)
        }
        guard result == .success else { return nil }
        while let current = element {
            guard let role = axValue(current, "AXRole") as? String,
                  !["AXWebArea", "AXWindow", "AXApplication", "AXTextField", "AXTextArea"].contains(role) else { break }
            var actions: CFArray?
            if AXUIElementCopyActionNames(current, &actions) == .success,
               (actions as? [String])?.contains(kAXPressAction as String) == true { return current }
            guard let parent = axValue(current, "AXParent"), !CFEqual(current, parent) else { break }
            element = (parent as! AXUIElement)
        }
        return nil
    }
    // In compact layout the active tab contains the Smart Search field. A
    // generic AXPress on its ancestor selects the tab without starting editing.
    private func focusToolbarField(at point: CGPoint) -> Bool {
        guard showsToolbar, let pinnedWindow,
              point.y < displayBounds.minY + chromeBottom else { return false }
        func field(in node: AXUIElement, depth: Int, insideToolbar: Bool) -> AXUIElement? {
            guard depth < 16, let role = axValue(node, "AXRole") as? String,
                  role != "AXWebArea", role != "AXScrollArea" else { return nil }
            if insideToolbar, ["AXTextField", "AXComboBox"].contains(role),
               let origin = pointOf(node), let size = sizeOf(node),
               CGRect(origin: origin, size: size).contains(point) { return node }
            for child in axValue(node, "AXChildren") as? [AXUIElement] ?? [] {
                if let match = field(in: child, depth: depth + 1, insideToolbar: insideToolbar || role == "AXToolbar") { return match }
            }
            return nil
        }
        guard let element = field(in: pinnedWindow, depth: 0, insideToolbar: false),
              axValue(element, "AXFocused") as? Bool != true,
              AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else { return false }
        addressEditing = true
        ignoreAddressFocus = false
        return true
    }
    override func mouseDown(with e: NSEvent) {
        stopAutoScroll()
        if e.modifierFlags.contains([.command, .option]) { window?.performDrag(with: e); return }
        let local = convert(e.locationInWindow, from: nil)
        guard inputEnabled, imageRect.contains(local) else { return }
        window?.makeFirstResponder(self)
        buttons.insert(CGMouseButton.left.rawValue)
        pressedOverlay = nil
        if addressEditing || showsToolbar {
            let point = mapped(local)
            let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, 0) as? [[String: Any]] ?? []
            if let destination = overlay(at: point, windows: windows) {
                pressedOverlay = destination
                if addressEditing && point.y >= displayBounds.minY + chromeBottom {
                    postMouse(e, .leftMouseDown, .left)
                    return
                }
            }
        }
        if e.modifierFlags.intersection([.command, .option, .shift, .control]).isEmpty {
            pendingDown = e
            pendingPoint = mapped(local)
        } else {
            postMouse(e, .leftMouseDown, .left)
        }
    }
    override func mouseUp(with e: NSEvent) {
        defer {
            let clickedPanel = pressedOverlay != nil && addressEditing
            pressedOverlay = nil
            buttons.remove(CGMouseButton.left.rawValue)
            let point = mapped(convert(e.locationInWindow, from: nil))
            if !clickedPanel && point.y >= displayBounds.minY + chromeBottom {
                addressEditing = false
                ignoreAddressFocus = true
            } else { ignoreAddressFocus = false }
        }
        if let down = pendingDown {
            pendingDown = nil
            if down.clickCount == 1, focusToolbarField(at: pendingPoint) { return }
            if pressedOverlay == nil, let element = clickableElement(at: pendingPoint) {
                let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
                if result == .success || result == .cannotComplete { return }
            }
            postMouse(down, .leftMouseDown, .left)
        }
        postMouse(e, .leftMouseUp, .left)
    }
    override func mouseDragged(with e: NSEvent) {
        if let down = pendingDown {
            if hypot(e.locationInWindow.x - down.locationInWindow.x,
                     e.locationInWindow.y - down.locationInWindow.y) < 3 { return }
            pendingDown = nil
            postMouse(down, .leftMouseDown, .left)
        }
        postMouse(e, .leftMouseDragged, .left)
    }
    override func rightMouseDown(with e: NSEvent) { guard inputEnabled, imageRect.contains(convert(e.locationInWindow, from: nil)) else { return }; buttons.insert(CGMouseButton.right.rawValue); postMouse(e, .rightMouseDown, .right) }
    override func rightMouseUp(with e: NSEvent) { postMouse(e, .rightMouseUp, .right); buttons.remove(CGMouseButton.right.rawValue) }
    override func rightMouseDragged(with e: NSEvent) { postMouse(e, .rightMouseDragged, .right) }
    private var middleHeld = false
    private var hardwareMiddleDown = false
    private var scrollAnchor: CGPoint?
    private let scrollMarker = CALayer()
    private var lastScrollTick: TimeInterval = 0

    private func middleRole(at point: CGPoint) -> String? {
        let app = AXUIElementCreateApplication(targetPID)
        AXUIElementSetMessagingTimeout(app, 0.12)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success else { return nil }
        for _ in 0..<16 {
            guard let el = hit else { break }
            let role = axValue(el, "AXRole") as? String
            if role == "AXLink" || role == "AXWebArea" { return role }
            guard let parent = axValue(el, "AXParent") else { break }
            hit = (parent as! AXUIElement)
        }
        return nil
    }
    private func stopAutoScroll() {
        scrollMarker.removeFromSuperlayer()
        scrollAnchor = nil
    }
    var closeLeftTab: ((CGPoint) -> Bool)?
    private lazy var topClose: NSButton = {
        let button = NSButton(image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close tab")!, target: self, action: #selector(closeHoveredTab))
        button.isBordered = false
        button.toolTip = "Close tab"
        return button
    }()
    private var hoveredTab: AXUIElement?
    private var topRows: [(AXUIElement, CGRect)] = []
    private var nextTabRead: TimeInterval = 0
    func horizontalTabs() -> [(AXUIElement, CGRect)] {
        guard let pinnedWindow else { return [] }
        for group in axValue(pinnedWindow, "AXChildren") as? [AXUIElement] ?? [] where axValue(group, "AXRole") as? String == "AXGroup" {
            for bar in axValue(group, "AXChildren") as? [AXUIElement] ?? [] where (axValue(bar, "AXIdentifier") as? String)?.hasPrefix("TabBar?") == true {
                let children = axValue(bar, "AXChildren") as? [AXUIElement] ?? []
                return children.filter { axValue($0, "AXSubrole") as? String == "AXTabButton" }.map { tab in
                    (tab, CGRect(origin: pointOf(tab) ?? .zero, size: sizeOf(tab) ?? .zero))
                }
            }
        }
        return []
    }
    func updateTopClose(at local: CGPoint?) {
        guard let local, showsToolbar, imageRect.contains(local),
              mapped(local).y < displayBounds.minY + chromeBottom else {
            hoveredTab = nil
            topClose.removeFromSuperview()
            nextTabRead = 0
            return
        }
        let now = CACurrentMediaTime()
        if now >= nextTabRead {
            topRows = horizontalTabs()
            nextTabRead = now + 0.35
        }
        guard topRows.count > 1, let (tab, rect) = topRows.first(where: { $0.1.contains(mapped(local)) }) else {
            hoveredTab = nil
            topClose.removeFromSuperview()
            return
        }
        hoveredTab = tab
        let scale = imageRect.width / sourceRect.width
        let side = min(18, rect.width * scale, rect.height * scale)
        topClose.frame = CGRect(x: imageRect.minX + (rect.minX - sourceRect.minX) * scale,
                                y: imageRect.minY + (rect.midY - sourceRect.minY) * scale - side / 2,
                                width: side, height: side)
        if topClose.superview == nil { addSubview(topClose) }
    }
    @objc func closeHoveredTab() {
        guard let tab = hoveredTab, let id = targetWindowID else { return }
        let rows = horizontalTabs()
        if let index = rows.firstIndex(where: { CFEqual($0.0, tab) }) {
            _ = closeSafariTab(windowID: id, index: index + 1, count: rows.count)
        }
        updateTopClose(at: nil)
    }
    var willMiddleClickLink: (() -> Void)?
    func beginMiddle(at local: CGPoint) {
        guard inputEnabled, !middleHeld else { return }
        middleHeld = true
        if closeLeftTab?(local) == true { return }
        guard imageRect.contains(local) else { return }
        if showsToolbar, mapped(local).y < displayBounds.minY + chromeBottom {
            nextTabRead = 0
            updateTopClose(at: local)
            if hoveredTab != nil { closeHoveredTab(); return }
        }
        if scrollAnchor != nil { stopAutoScroll(); return }
        let point = mapped(local)
        let role = middleRole(at: point)
        if role == "AXWebArea" {
            scrollAnchor = local
            lastScrollTick = ProcessInfo.processInfo.systemUptime
            scrollMarker.contents = NSImage(systemSymbolName: "arrow.up.and.down.and.arrow.left.and.right", accessibilityDescription: "Autoscroll")?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            scrollMarker.backgroundColor = NSColor.lightGray.cgColor
            scrollMarker.cornerRadius = 12
            scrollMarker.frame = CGRect(x: local.x-12, y: local.y-12, width: 24, height: 24)
            layer?.addSublayer(scrollMarker)
            return
        }
        // Safari's native Command-click opens a link using its tab preferences.
        let button: CGMouseButton = role == "AXLink" ? .left : .center
        if button == .left { willMiddleClickLink?() }
        let types: [CGEventType] = button == .left ? [.leftMouseDown, .leftMouseUp] : [.otherMouseDown, .otherMouseUp]
        for type in types {
            if let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button) {
                event.flags = button == .left ? .maskCommand : []
                event.setIntegerValueField(.mouseEventClickState, value: 1)
                postPointerEvent(event, at: point)
            }
        }
    }
    func updateMiddlePointer(at local: CGPoint, overViewer: Bool, pressed: Bool) {
        if pressed != hardwareMiddleDown {
            hardwareMiddleDown = pressed
            if pressed && overViewer { beginMiddle(at: local) }
            if !pressed { middleHeld = false }
        }
        guard let anchor = scrollAnchor else { return }
        guard overViewer, imageRect.contains(local) else { stopAutoScroll(); return }
        let now = ProcessInfo.processInfo.systemUptime
        let dt = min(0.05, now - lastScrollTick)
        guard dt >= 1.0 / 60 else { return }
        lastScrollTick = now
        func delta(_ offset: CGFloat) -> Int32 {
            guard abs(offset) > 5 else { return 0 }
            return Int32((-offset * 5 * dt).rounded())
        }
        let y = delta(local.y-anchor.y), x = delta(local.x-anchor.x)
        if (x != 0 || y != 0), let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0) {
            postPointerEvent(wheel, at: mapped(anchor))
        }
    }
    override func otherMouseDown(with e: NSEvent) {
        if e.buttonNumber == 2 { beginMiddle(at: convert(e.locationInWindow, from: nil)) }
        else if let button = CGMouseButton(rawValue: UInt32(e.buttonNumber)) { postMouse(e, .otherMouseDown, button) }
    }
    override func otherMouseUp(with e: NSEvent) {
        if e.buttonNumber == 2 { middleHeld = false }
        else if let button = CGMouseButton(rawValue: UInt32(e.buttonNumber)) { postMouse(e, .otherMouseUp, button) }
    }
    override func otherMouseDragged(with e: NSEvent) {
        if e.buttonNumber != 2, let button = CGMouseButton(rawValue: UInt32(e.buttonNumber)) { postMouse(e, .otherMouseDragged, button) }
    }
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
    var didReopenTab: (() -> Void)?
    func forwardKey(_ e: NSEvent) {
        guard inputEnabled else { return }
        updateAddressEditing(for: e)
        e.cgEvent?.copy()?.postToPid(targetPID)
        if e.type == .keyDown, e.charactersIgnoringModifiers?.lowercased() == "t",
           e.modifierFlags.intersection([.command, .shift, .control, .option]) == [.command, .shift] {
            didReopenTab?()
        }
    }
    func updateAddressEditing(for e: NSEvent) {
        if e.type == .keyDown {
            if e.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
               e.charactersIgnoringModifiers?.lowercased() == "l" {
                addressEditing = true
                ignoreAddressFocus = false
            } else if [36, 53, 76].contains(e.keyCode), addressEditing {
                addressEditing = false
                ignoreAddressFocus = true
            }
        }
    }
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        // Keep the wrapper's escape and quit commands local.
        if e.modifierFlags.contains(.command), ["q", "."].contains(e.charactersIgnoringModifiers ?? "") { return false }
        guard inputEnabled else { return false }
        forwardKey(e); return true
    }
    func releaseButtons() {
        stopAutoScroll()
        middleHeld = false
        if pendingDown != nil { buttons.remove(CGMouseButton.left.rawValue); pendingDown = nil }
        guard targetPID != 0 else { return }
        for raw in buttons {
            let button = CGMouseButton(rawValue: raw) ?? .left
            let type: CGEventType = button == .left ? .leftMouseUp : button == .right ? .rightMouseUp : .otherMouseUp
            let point = pressedOverlay?.bounds.origin ?? displayBounds.origin
            if let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button) { postPointerEvent(event, at: point) }
        }
        pressedOverlay = nil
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

// Static pieces of the welcome demo, drawn top-left in a 560×250 design space.
private enum HeroArt {
    static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }
    static func serif(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        return base.fontDescriptor.withDesign(.serif).flatMap { NSFont(descriptor: $0, size: size) } ?? base
    }
    static func box(_ rect: CGRect, _ color: NSColor, radius: CGFloat = 0) {
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
    }
    static func text(_ string: String, _ font: NSFont, _ color: NSColor, in rect: CGRect, kern: CGFloat = 0,
                     leading: CGFloat = 0, align: NSTextAlignment = .left, truncate: Bool = false) {
        let style = NSMutableParagraphStyle()
        style.alignment = align
        style.lineBreakMode = truncate ? .byTruncatingTail : .byWordWrapping
        if leading > 0 { style.minimumLineHeight = leading; style.maximumLineHeight = leading }
        NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color, .kern: kern, .paragraphStyle: style])
            .draw(with: rect, options: [.usesLineFragmentOrigin])
    }
    static func image(_ size: CGSize, scale: CGFloat, _ draw: @escaping (CGRect) -> Void) -> Any {
        NSImage(size: size, flipped: true) { rect in draw(rect); return true }.layerContents(forContentsScale: scale)
    }

    static func page(_ r: CGRect) {
        box(r, rgb(0.984, 0.969, 0.941))
        let ink = rgb(0.11, 0.11, 0.13), rust = rgb(0.76, 0.31, 0.20), grey = rgb(0.45, 0.44, 0.43)
        let x: CGFloat = 44, w: CGFloat = 274
        text("FIELD NOTES  ·  NO. 12", .systemFont(ofSize: 7.5, weight: .bold), rust,
             in: CGRect(x: x, y: 26, width: w, height: 11), kern: 1.1)
        text("The Long Way\nAround the Lake", serif(25, .bold), ink,
             in: CGRect(x: x, y: 40, width: w, height: 60), kern: -0.3, leading: 28)
        text("Words by Mara Lindqvist  ·  9 min read", .systemFont(ofSize: 8.5, weight: .medium), grey,
             in: CGRect(x: x, y: 104, width: w, height: 12))
        box(CGRect(x: x, y: 123, width: 28, height: 1.5), rust)
        text("By the third morning the ferry had stopped feeling like transport and started feeling like a habit. "
             + "We left the car at the northern landing, shouldered two days of bread and coffee, and followed the "
             + "shoreline path to where the map gave up drawing it. The water kept its own hours, silver before "
             + "breakfast and green by noon, and nobody on the trail seemed in any hurry to arrive.",
             serif(9.5, .regular), rgb(0.24, 0.24, 0.27), in: CGRect(x: x, y: 133, width: w, height: 150), leading: 14.5)
        picture(CGRect(x: 346, y: 30, width: 170, height: 186))
        text("Dawn at the northern landing.", serif(7.5, .regular), grey, in: CGRect(x: 346, y: 222, width: 170, height: 11))
    }
    static func picture(_ f: CGRect) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(roundedRect: f, xRadius: 5, yRadius: 5).addClip()
        let w = f.width, h = f.height
        func at(_ px: CGFloat, _ py: CGFloat) -> CGPoint { CGPoint(x: f.minX + w * px, y: f.minY + h * py) }
        NSGradient(colors: [rgb(0.36, 0.45, 0.70), rgb(0.86, 0.62, 0.60), rgb(0.98, 0.78, 0.60)])?
            .draw(from: at(0.5, 0), to: at(0.5, 0.62), options: [.drawsAfterEndingLocation])
        let sun = at(0.66, 0.40)
        rgb(1, 0.89, 0.72).setFill()
        NSBezierPath(ovalIn: CGRect(x: sun.x - 10, y: sun.y - 10, width: 20, height: 20)).fill()
        let ridge = NSBezierPath()
        ridge.move(to: at(0, 1)); ridge.line(to: at(0, 0.52))
        ridge.curve(to: at(1, 0.60), controlPoint1: at(0.33, 0.36), controlPoint2: at(0.64, 0.66))
        ridge.line(to: at(1, 1)); ridge.close()
        rgb(0.40, 0.40, 0.56).setFill(); ridge.fill()
        NSGradient(starting: rgb(0.93, 0.70, 0.62), ending: rgb(0.45, 0.50, 0.70))?
            .draw(from: at(0.5, 0.64), to: at(0.5, 1), options: [])
        for (py, width) in [(0.68, 26.0), (0.73, 18.0), (0.79, 10.0)] as [(CGFloat, CGFloat)] {
            box(CGRect(x: sun.x - width / 2, y: f.minY + h * py, width: width, height: 1.5), rgb(1, 0.90, 0.76, 0.8), radius: 0.75)
        }
        let shore = NSBezierPath()
        shore.move(to: at(0, 1)); shore.line(to: at(0, 0.80))
        shore.curve(to: at(0.78, 1), controlPoint1: at(0.30, 0.76), controlPoint2: at(0.55, 0.92))
        shore.close()
        rgb(0.16, 0.20, 0.30).setFill(); shore.fill()
    }
    // The column is 28pt taller than the page so it also covers the corner beside the address bar.
    static func column(_ r: CGRect) {
        box(r, rgb(0.145, 0.145, 0.155))
        box(CGRect(x: r.maxX - 0.5, y: 0, width: 0.5, height: r.height), rgb(1, 1, 1, 0.08))
        let tabs: [(String, NSColor)] = [
            ("The Long Way Around the Lake", rgb(0.76, 0.31, 0.20)), ("Ferry timetable", rgb(0.25, 0.62, 0.62)),
            ("Trail map: North Shore", rgb(0.90, 0.68, 0.25)), ("Weather this weekend", rgb(0.35, 0.55, 0.92))]
        for (i, tab) in tabs.enumerated() {
            let row = CGRect(x: 8, y: 40 + CGFloat(i) * 30, width: r.width - 16, height: 26)
            if i == 0 { box(row, rgb(1, 1, 1, 0.13), radius: 6) }
            box(CGRect(x: row.minX + 8, y: row.minY + 8, width: 10, height: 10), tab.1, radius: 2.5)
            text(tab.0, .systemFont(ofSize: 9.5, weight: i == 0 ? .medium : .regular), rgb(1, 1, 1, i == 0 ? 0.95 : 0.6),
                 in: CGRect(x: row.minX + 25, y: row.minY + 7, width: row.width - 33, height: 13), truncate: true)
        }
        text("+   New Tab", .systemFont(ofSize: 9.5), rgb(1, 1, 1, 0.38), in: CGRect(x: 17, y: 169, width: 110, height: 13))
    }
    static func bar(_ r: CGRect) {
        box(r, rgb(0.165, 0.165, 0.175))
        box(CGRect(x: 0, y: r.maxY - 0.5, width: r.width, height: 0.5), rgb(0, 0, 0, 0.5))
        text("‹   ›", .systemFont(ofSize: 15, weight: .medium), rgb(1, 1, 1, 0.42), in: CGRect(x: 16, y: 3, width: 60, height: 20))
        let field = CGRect(x: r.midX - 130, y: 5, width: 260, height: 18)
        box(field, rgb(1, 1, 1, 0.10), radius: 6)
        text("fieldnotes.example", .systemFont(ofSize: 9), rgb(1, 1, 1, 0.8),
             in: CGRect(x: field.minX, y: field.minY + 3, width: field.width, height: 12), align: .center)
    }
    static func pointer(_ r: CGRect) {
        let arrow = NSBezierPath()
        let points: [(CGFloat, CGFloat)] = [(2, 2), (2, 18), (6, 14.2), (9, 21), (11.6, 19.9), (8.7, 13.3), (14, 13.3)]
        arrow.move(to: CGPoint(x: points[0].0, y: points[0].1))
        for point in points.dropFirst() { arrow.line(to: CGPoint(x: point.0, y: point.1)) }
        arrow.close()
        arrow.lineJoinStyle = .round
        arrow.lineWidth = 2.4
        NSColor.white.setStroke(); arrow.stroke()
        NSColor.black.setFill(); arrow.fill()
    }
}

// The welcome artwork is the demo: a Safari page whose tab column slides in from
// the left edge and whose address bar drops from the top, using the app's own
// 0.18s smoothstep. It animates only while it is on screen.
private final class WelcomeHero: NSView {
    static let design = CGSize(width: 560, height: 250)
    private let stage = CALayer(), shadowLayer = CALayer(), frameLayer = CALayer(), content = CALayer()
    private let page = CALayer(), column = CALayer(), bar = CALayer(), pointer = CALayer()
    private let leftGlow = CALayer(), topGlow = CALayer()
    private var renderedScale: CGFloat = 0
    private var animating = false
    private let rest = CGPoint(x: 330, y: 150)
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        let size = Self.design, full = CGRect(origin: .zero, size: size)
        let dark = HeroArt.rgb(0.11, 0.11, 0.118).cgColor
        stage.anchorPoint = .zero
        stage.bounds = full
        shadowLayer.frame = full
        shadowLayer.backgroundColor = dark
        shadowLayer.cornerRadius = 12
        shadowLayer.shadowColor = NSColor.black.cgColor
        shadowLayer.shadowOpacity = 0.3
        shadowLayer.shadowRadius = 18
        shadowLayer.shadowOffset = .zero
        frameLayer.frame = full
        frameLayer.backgroundColor = dark
        frameLayer.cornerRadius = 12
        frameLayer.cornerCurve = .continuous
        frameLayer.masksToBounds = true
        frameLayer.borderWidth = 0.5
        frameLayer.borderColor = NSColor.black.withAlphaComponent(0.35).cgColor
        content.anchorPoint = .zero
        content.bounds = full
        page.frame = full
        column.frame = CGRect(x: -150, y: -28, width: 150, height: size.height + 28)
        bar.frame = CGRect(x: 0, y: -28, width: size.width, height: 28)
        leftGlow.frame = CGRect(x: 0, y: 0, width: 2, height: size.height)
        topGlow.frame = CGRect(x: 0, y: 0, width: size.width, height: 2)
        for glow in [leftGlow, topGlow] {
            glow.shadowOpacity = 0.9
            glow.shadowRadius = 6
            glow.shadowOffset = .zero
            glow.isHidden = true
        }
        pointer.bounds = CGRect(x: 0, y: 0, width: 16, height: 23)
        pointer.anchorPoint = CGPoint(x: 2.0 / 16, y: 2.0 / 23)
        pointer.position = rest
        pointer.shadowOpacity = 0.3
        pointer.shadowRadius = 1.5
        pointer.shadowOffset = .zero
        for piece in [page, column, bar] { content.addSublayer(piece) }
        for piece in [content, leftGlow, topGlow] { frameLayer.addSublayer(piece) }
        for piece in [shadowLayer, frameLayer, pointer] { stage.addSublayer(piece) }
        layer?.addSublayer(stage)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Safari showing only a page. Tabs slide in from the left edge and the address bar from the top.")
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refresh),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }
    required init?(coder: NSCoder) { return nil }

    override func layout() {
        super.layout()
        let scale = min(bounds.width / Self.design.width, bounds.height / Self.design.height)
        guard scale > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stage.position = CGPoint(x: (bounds.width - Self.design.width * scale) / 2, y: 0)
        stage.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
        // Render above the largest layout scale (720 / 560) so text stays sharp.
        let pixels = (window?.backingScaleFactor ?? 2) * 1.3
        if pixels != renderedScale {
            renderedScale = pixels
            page.contents = HeroArt.image(page.bounds.size, scale: pixels, HeroArt.page)
            column.contents = HeroArt.image(column.bounds.size, scale: pixels, HeroArt.column)
            bar.contents = HeroArt.image(bar.bounds.size, scale: pixels, HeroArt.bar)
            pointer.contents = HeroArt.image(pointer.bounds.size, scale: pixels, HeroArt.pointer)
        }
        CATransaction.commit()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(refresh),
                name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        needsLayout = true
        refresh()
    }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); needsLayout = true }
    override func viewDidHide() { super.viewDidHide(); refresh() }
    override func viewDidUnhide() { super.viewDidUnhide(); refresh() }

    @objc private func refresh() {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let visible = window?.occlusionState.contains(.visible) == true && !isHiddenOrHasHiddenAncestor
        let accent = NSColor.controlAccentColor.usingColorSpace(.sRGB)?.cgColor ?? NSColor.systemBlue.cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Reduce Motion: one still frame with both panels half revealed.
        content.position = reduce ? CGPoint(x: 75, y: 14) : .zero
        pointer.opacity = reduce ? 0 : 1
        for glow in [leftGlow, topGlow] {
            glow.backgroundColor = accent
            glow.shadowColor = accent
            glow.isHidden = !reduce
        }
        CATransaction.commit()
        let run = visible && !reduce
        guard run != animating else { return }
        animating = run
        for piece in [content, pointer] { piece.removeAllAnimations() }
        guard run else { return }
        func at(_ x: CGFloat, _ y: CGFloat) -> NSValue { NSValue(point: NSPoint(x: x, y: y)) }
        func loop(_ keyPath: String, _ keys: [(TimeInterval, Any)], _ timing: (Int) -> CAMediaTimingFunction) -> CAKeyframeAnimation {
            let animation = CAKeyframeAnimation(keyPath: keyPath)
            animation.values = keys.map { $0.1 }
            animation.keyTimes = keys.map { NSNumber(value: $0.0 / 6) }
            animation.timingFunctions = (0..<keys.count - 1).map(timing)
            animation.duration = 6
            animation.repeatCount = .infinity
            animation.isRemovedOnCompletion = false
            return animation
        }
        // RevealSlide's smoothstep, 3t² − 2t³, as a Bézier with linear time.
        let smooth = CAMediaTimingFunction(controlPoints: 1.0 / 3, 0, 2.0 / 3, 1)
        let linear = CAMediaTimingFunction(name: .linear), ease = CAMediaTimingFunction(name: .easeInEaseOut)
        content.add(loop("position", [
            (0, at(0, 0)), (1.05, at(0, 0)), (1.23, at(150, 0)), (2.35, at(150, 0)), (2.53, at(0, 0)),
            (3.45, at(0, 0)), (3.63, at(0, 28)), (4.35, at(0, 28)), (4.53, at(0, 0)), (6, at(0, 0))
        ]) { [1, 3, 5, 7].contains($0) ? smooth : linear }, forKey: "demo")
        pointer.add(loop("position", [
            (0, at(rest.x, rest.y)), (0.9, at(4, 118)), (1.3, at(4, 118)), (1.9, at(62, 74)), (2.15, at(62, 74)),
            (2.6, at(300, 140)), (2.75, at(300, 140)), (3.3, at(300, 3)), (3.7, at(300, 3)), (4.0, at(286, 14)),
            (4.2, at(286, 14)), (4.6, at(372, 168)), (4.9, at(372, 168)), (6, at(rest.x, rest.y))
        ]) { _ in ease }, forKey: "demo")
        pointer.add(loop("opacity", [(0, 0), (0.25, 1), (4.6, 1), (4.9, 0), (6, 0)]) { _ in linear }, forKey: "fade")
    }
}

// An accent-filled default button. A standard push button draws grey in this
// non-activating panel whenever the panel is not key.
final class PrimaryButton: NSButton {
    override var title: String { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    override var isEnabled: Bool { didSet { needsDisplay = true } }
    private var label: NSAttributedString {
        NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: NSColor.white])
    }
    override var intrinsicContentSize: NSSize { NSSize(width: ceil(label.size().width) + 48, height: 34) }
    override func draw(_ dirtyRect: NSRect) {
        let accent = NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? .systemBlue
        let fill = isHighlighted ? (accent.blended(withFraction: 0.18, of: .black) ?? accent) : accent
        fill.withAlphaComponent(isEnabled ? 1 : 0.4).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()
        let size = label.size()
        label.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
    }
}

// The welcome page scrolls independently of the fixed-size permissions view.
private final class WelcomePage: NSView {
    override var isFlipped: Bool { true }
    let hero = WelcomeHero()
    let action = PrimaryButton(title: "Get Started", target: nil, action: nil)
    private let title = WelcomePage.label("Full-screen Safari.\nIn a window.", 58, .bold)
    private let intro = WelcomePage.label("Give the whole window to the page. Read with a little more room, or keep Safari beside the app you’re working in.", 21, .regular)
    private let mechanism = WelcomePage.label("A display just for Safari.", 32, .bold)
    private let explanation = WelcomePage.label("Minimalism creates a virtual display on your Mac and moves your Safari window there. Safari goes full screen on that display. A live view of the page comes back to your desktop in a window you can move, resize, and use as usual.", 18, .regular)
    private let edges = WelcomePage.label("Your tabs are still there.", 24, .semibold)
    private let edgeDetail = WelcomePage.label("Move to the left edge to switch tabs. Reach for the top to use the address bar. Move back to the page and the controls slide away.", 17, .regular)
    private let windows = WelcomePage.label("Room for another window.", 24, .semibold)
    private let windowDetail = WelcomePage.label("Keep a reference open beside your writing. Each Safari window has its own view. When you’re done, restore Safari from the menu bar.", 17, .regular)
    private var heroBand = NSRect.zero
    private var detailBand = NSRect.zero
    private static func label(_ text: String, _ size: CGFloat, _ weight: NSFont.Weight) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = .labelColor
        label.maximumNumberOfLines = 0
        return label
    }
    override init(frame: NSRect) {
        super.init(frame: frame)
        for view in [title, intro, mechanism, explanation, edges, edgeDetail, windows, windowDetail] { addSubview(view) }
        for body in [intro, explanation, edgeDetail, windowDetail] { body.textColor = .secondaryLabelColor }
        addSubview(hero); addSubview(action)
    }
    required init?(coder: NSCoder) { nil }

    func fit(_ viewport: NSSize) {
        let width = viewport.width
        let margin = max(30, (width - 1390) / 2)
        let inset = max(margin, min(84, width * 0.06))
        let usable = max(100, width - 2 * inset)
        let wide = usable >= 840
        func place(_ label: NSTextField, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat) -> CGFloat {
            label.preferredMaxLayoutWidth = w
            let height = ceil(label.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: w, height: 2000)).height) + 3
            label.frame = NSRect(x: x, y: y, width: w, height: height)
            return label.frame.maxY
        }
        title.font = .systemFont(ofSize: wide ? min(74, usable * 0.057) : 46, weight: .bold)
        let col = wide ? usable * 0.42 : usable
        let y = wide ? max(70, min(140, viewport.height * 0.12)) : 38
        let titleEnd = place(title, inset, y, col)
        let textEnd = place(intro, inset, titleEnd + 15, min(col, 500))
        action.frame = NSRect(origin: NSPoint(x: inset, y: textEnd + 22), size: action.intrinsicContentSize)
        let artWidth = wide ? usable * 0.52 : min(usable, 610)
        let artHeight = artWidth / 2.24
        hero.frame = NSRect(x: wide ? width-inset-artWidth : (width-artWidth)/2,
                            y: wide ? max(40, (y+action.frame.maxY-artHeight)/2) : action.frame.maxY+36,
                            width: artWidth, height: artHeight)
        heroBand = NSRect(x: 0, y: 0, width: width, height: max(action.frame.maxY,hero.frame.maxY) + (wide ? 80 : 42))
        let sectionY = heroBand.maxY + (wide ? 58 : 32)
        let mechanismEnd = place(mechanism, inset, sectionY, col)
        let bodyX = wide ? inset + usable * 0.48 : inset
        let bodyEnd = place(explanation, bodyX, wide ? sectionY : mechanismEnd+12, min(690, width-inset-bodyX))
        let detailsY = max(bodyEnd, mechanismEnd) + 44
        detailBand = NSRect(x: inset, y: detailsY, width: usable, height: 1)
        let featureWidth = wide ? usable*0.44 : usable
        let edgeEnd = place(edges, inset, detailsY+30, featureWidth)
        let edgeBodyEnd = place(edgeDetail, inset, edgeEnd+8, featureWidth)
        let windowX = wide ? bodyX : inset
        let windowEnd = place(windows, windowX, wide ? detailsY+30 : edgeBodyEnd+28, featureWidth)
        let bottom = place(windowDetail, windowX, windowEnd+8, featureWidth)
        setFrameSize(NSSize(width: width, height: max(viewport.height, max(bottom,edgeBodyEnd)+52)))
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill(); bounds.fill()
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua,.aqua]) == .darkAqua
        let start = dark ? NSColor(srgbRed: 0.09, green: 0.14, blue: 0.16, alpha: 1) : NSColor(srgbRed: 0.98, green: 0.97, blue: 0.93, alpha: 1)
        let end = dark ? NSColor(srgbRed: 0.16, green: 0.22, blue: 0.22, alpha: 1) : NSColor(srgbRed: 0.83, green: 0.91, blue: 0.90, alpha: 1)
        NSGradient(starting: start, ending: end)?.draw(in: heroBand, angle: 0)
        NSColor.separatorColor.setFill(); detailBand.fill()
    }
}

private final class WelcomeScroll: NSScrollView {
    let page = WelcomePage(frame: .zero)
    override init(frame: NSRect) {
        super.init(frame: frame)
        hasVerticalScroller = true; scrollerStyle = .overlay
        documentView = page
    }
    required init?(coder: NSCoder) { nil }
    override func tile() {
        super.tile()
        if documentView != nil { page.fit(contentView.bounds.size) }
    }
}
@MainActor final class App: NSObject, NSApplicationDelegate, NSWindowDelegate, SCStreamDelegate {
    var window: ViewerWindow!
    var controls: NSStackView!
    var screenPermission: NSButton!
    var accessibilityPermission: NSButton!
    var screenAccessConfirmed = false
    var permissionTimer: Timer?
    var continueAfterPermissions = false
    private var showingSetup = false
    private let welcome = WelcomeScroll(frame: .zero)
    private let headline = NSTextField(labelWithString: "Set up Minimalism")
    var welcomeAction: NSButton { welcome.page.action }
    var welcomeVisible: Bool { !welcome.isHidden }
    var permissionRequestRunning = false
    var installed: Bool {
        let path = Bundle.main.bundleURL.resolvingSymlinksInPath().path
        return path.hasPrefix("/Applications/") || path.hasPrefix(NSHomeDirectory() + "/Applications/")
    }
    var permissionRows: NSStackView!
    var dragHelp: NSView!
    private weak var owner: App?
    private var additional: [CGWindowID: App] = [:]
    private var requestedID: CGWindowID?
    private var skippedID: CGWindowID?
    private var lastFocusedID: CGWindowID?
    private func session(for id: CGWindowID) -> App? {
        sessions.first { $0.active && $0.canvas.targetWindowID == id }
    }
    private func makeChild(for id: CGWindowID) -> App {
        let child = App()
        child.owner = self; child.requestedID = id
        additional[id] = child
        child.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        child.window.cascadeTopLeft(from: NSPoint(x: window.frame.minX, y: window.frame.maxY))
        return child
    }
    func verifySessionRouting() {
        let child = makeChild(for: 202)
        active = true; canvas.targetWindowID = 101
        child.active = true; child.canvas.targetWindowID = 202
        require(window !== child.window && canvas !== child.canvas && session(for: 101) === self && session(for: 202) === child)
        require(child.tray == nil && child.signalSources.isEmpty)
        child.discardChild()
        require(session(for: 202) == nil && session(for: 101) === self)
        active = false; canvas.targetWindowID = nil
        print("PASS: independent viewer windows, routing by Safari window ID, and isolated removal")
    }
    private let loginItem = NSMenuItem()
    private var sessions: [App] { [self] + Array(additional.values) }

    private func refreshLoginItem() {
        let service = SMAppService.mainApp
        loginItem.state = service.status == .enabled ? .on : .off
        loginItem.title = service.status == .requiresApproval ? "Approve Open at Login…" : "Open at Login"
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled: try service.unregister()
            case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
            default: try service.register()
            }
        } catch { diagnostic("login item: " + error.localizedDescription) }
        refreshLoginItem()
    }
    private var tray: NSStatusItem?
    private let enableItem = NSMenuItem()
    private let autoItem = NSMenuItem()
    private var automatic: Bool { UserDefaults.standard.object(forKey: "AutoPinSafari") as? Bool ?? true }
    private var windowReady = false
    private func initialFrame() -> CGRect {
        let saved = UserDefaults.standard.string(forKey: "PinnedViewerFrame").map(NSRectFromString)
        let screens = NSScreen.screens.filter { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return true }
            return CGDisplayVendorNumber(number.uint32Value) != 0x5A1C
        }
        let screen = saved.flatMap { rect in screens.filter { $0.visibleFrame.intersects(rect) }.max {
            let a = $0.visibleFrame.intersection(rect), b = $1.visibleFrame.intersection(rect)
            return a.width * a.height < b.width * b.height
        } } ?? NSScreen.main
        let area = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1200, height: 800)
        let valid = saved.flatMap { $0.width >= 640 && $0.height >= 480 ? $0 : nil }
        let w = min(valid?.width ?? 1200, area.width), h = min(valid?.height ?? 800, area.height)
        return CGRect(x: min(max(valid?.minX ?? area.midX - w/2, area.minX), area.maxX-w),
                      y: min(max(valid?.minY ?? area.midY - h/2, area.minY), area.maxY-h), width: w, height: h)
    }
    let setupSize = NSSize(width: 540, height: 310)
    var startTask: Task<Void, Never>?
    var resizeTask: Task<Void, Never>?
    var signalSources: [DispatchSourceSignal] = []
    let status = NSTextField(wrappingLabelWithString: "")
    let startButton = PrimaryButton(title: "Open in Minimalism", target: nil, action: nil)
    let stopButton = NSButton(title: "Restore Safari", target: nil, action: nil)
    let canvas = SafariView()
    var displayCapture: SidebarDisplayCapture?
    lazy var frames = Frames(queue: frameQueue, metal: canvas.metal)
    private var promotion: Task<Void, Never>?
    private var promotedFrames: Frames?
    private var retryCaptureAfter: TimeInterval = 0
    var display: SidebarVirtualDisplay?
    var stream: SCStream?
    var safariWindow: AXUIElement?
    var safariApp: AXUIElement?
    var savedPosition = CGPoint.zero
    var savedSize = CGSize.zero
    var canvasBottom: NSLayoutConstraint!
    var savedToolbar: Bool?
    var receivedFrame = false
    var originalDisplays: [CGDirectDisplayID: CGRect] = [:]
    var busy = false
    var closing = false
    var terminationReady = false
    var active = false
    var wakeTask: Task<Void, Never>?
    var displaysAsleep = false
    private var followPaused = false
    private var undersizedSamples = 0
    var heartbeat: Timer?
    private var deferredHoverHeartbeat = false
    var pointerDisplayLink: CADisplayLink?
    let tabPreview = TabPreview()
    let expandedTabs = TabPreview()
    private var tabRefreshPending = false
    private var cachedTabs: (CGWindowID, TabSnapshot, TimeInterval)?
    private func refreshTabs(_ id: CGWindowID) {
        guard !tabRefreshPending else { return }
        tabRefreshPending = true
        let session = hover, revision = expandedTabs.revision
        Task { @MainActor in
            defer { tabRefreshPending = false }
            let snapshot = await Task.detached(priority: .utility) { TabSnapshot.read(id) }.value
            guard active, hover === session, let snapshot, revision == expandedTabs.revision else { return }
            cachedTabs = (id, snapshot, CACurrentMediaTime())
            if leftSlide.target > 0, let document = tabsScroll.documentView {
                expandedTabs.show(in: document, windowID: id, expanded: true, snapshot: snapshot)
            }
        }
    }
    private var reopenRefresh: Task<Void, Never>?
    let tabsScroll = NSScrollView()
    private let slidingTitle = SlidingTitleBar()
    private var leftSlide = RevealSlide()
    private var toolbarSlide = RevealSlide()
    private var titleSlide = RevealSlide()
    private let titleHeight: CGFloat = 28
    var hover: SafariHover?
    var lastHitCheck: TimeInterval = 0
    var viewerHit = false
    var lastFailure: String?
    var verifiedSession = false
    let frameQueue = DispatchQueue(label: "safari-window.frames", qos: .userInteractive)

    func applicationDidFinishLaunching(_ note: Notification) {
        diagnostic("launched; screen=\(CGPreflightScreenCaptureAccess()) accessibility=\(AXIsProcessTrusted())")
        let notifications = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification] {
            notifications.addObserver(self, selector: #selector(displaySleeping), name: name, object: nil)
        }
        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification] {
            notifications.addObserver(self, selector: #selector(displayAwake), name: name, object: nil)
        }
        window = ViewerWindow(contentRect: NSRect(x: 0, y: 0, width: setupSize.width, height: setupSize.height), styleMask: [.nonactivatingPanel, .titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Minimalism for Safari"
        window.contentMinSize = NSSize(width: 640, height: 440)
        window.delegate = self
        window.hidesOnDeactivate = false
        window.acceptsMouseMovedEvents = true
        window.isReleasedWhenClosed = false
        window.setFrame(initialFrame(), display: false)
        windowReady = true
        let content = window.contentView!
        screenPermission = NSButton(title: "Enable Screen Recording", target: self, action: #selector(requestScreenPermission))
        accessibilityPermission = NSButton(title: "Enable Accessibility", target: self, action: #selector(requestAccessibilityPermission))
        startButton.target = self; startButton.action = #selector(beginBrowsing)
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
        icon.toolTip = "Drag Minimalism for Safari into System Settings."
        icon.widthAnchor.constraint(equalToConstant: 32).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 32).isActive = true
        let dragHint = NSTextField(labelWithString: "App missing in Settings? Drag this icon into the list or click +.")
        dragHint.font = .systemFont(ofSize: 11)
        dragHint.textColor = .secondaryLabelColor
        dragHelp = NSStackView(views: [icon, dragHint])
        startButton.isBordered = false
        startButton.keyEquivalent = "\r"

        status.stringValue = "Open a Safari window to get started."
        status.maximumNumberOfLines = 3
        status.alignment = .center
        status.textColor = .secondaryLabelColor
        headline.font = .systemFont(ofSize: 30, weight: .semibold)
        controls = NSStackView(views: [headline, permissionRows, dragHelp, status, startButton])
        welcome.page.action.target = self
        welcome.page.action.action = #selector(beginBrowsing)
        welcome.page.action.keyEquivalent = "\r"
        controls.orientation = .vertical
        controls.alignment = .centerX
        controls.spacing = 12
        controls.setCustomSpacing(8, after: headline)
        // Layer-backed without clipping: the hero shadow spills and setup can cross-fade.
        controls.wantsLayer = true
        controls.layer?.masksToBounds = false
        // The viewer has a black canvas even when macOS uses its light appearance.
        let sidebarAppearance = NSAppearance(named: .darkAqua)
        tabsScroll.appearance = sidebarAppearance
        tabsScroll.backgroundColor = .windowBackgroundColor
        expandedTabs.appearance = sidebarAppearance
        tabPreview.appearance = sidebarAppearance
        canvas.wantsLayer = true
        canvas.layer?.backgroundColor = NSColor.black.cgColor
        canvas.layer?.masksToBounds = true
        canvas.captureLayer.masksToBounds = true
        if let layer = canvas.metal?.layer { canvas.captureLayer.addSublayer(layer) }
        canvas.captureLayer.contentsGravity = .resize
        canvas.layer?.addSublayer(canvas.captureLayer)
        slidingTitle.wantsLayer = true
        slidingTitle.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        let label = NSTextField(labelWithString: window.title)
        label.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        label.alignment = .center
        label.frame = NSRect(x: 80, y: 4, width: max(0, canvas.bounds.width - 160), height: 20)
        label.autoresizingMask = [.width]
        slidingTitle.frame = NSRect(x: 0, y: -titleHeight, width: canvas.bounds.width, height: titleHeight)
        slidingTitle.autoresizingMask = [.width]
        slidingTitle.addSubview(label)
        for (index, type) in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].enumerated() {
            guard let button = NSWindow.standardWindowButton(type, for: [.titled, .closable, .miniaturizable, .resizable]) else { continue }
            button.setFrameOrigin(NSPoint(x: 8 + 20 * index, y: 7))
            button.target = window
            button.action = [#selector(NSWindow.performClose(_:)), #selector(NSWindow.miniaturize(_:)), #selector(NSWindow.zoom(_:))][index]
            slidingTitle.addSubview(button)
        }
        canvas.addSubview(slidingTitle)
        canvas.isHidden = true
        for view in [controls!, welcome, canvas] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        canvasBottom = canvas.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        func preferred(_ constraint: NSLayoutConstraint, _ priority: NSLayoutConstraint.Priority) -> NSLayoutConstraint {
            constraint.priority = priority
            return constraint
        }
        NSLayoutConstraint.activate([
            controls.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            controls.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            preferred(controls.widthAnchor.constraint(equalToConstant: 720), .defaultLow),
            controls.widthAnchor.constraint(lessThanOrEqualToConstant: 720),
            controls.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, constant: -80),
            welcome.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            welcome.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            welcome.topAnchor.constraint(equalTo: content.topAnchor),
            welcome.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            permissionRows.widthAnchor.constraint(lessThanOrEqualTo: controls.widthAnchor),
            preferred(permissionRows.widthAnchor.constraint(equalToConstant: 520), .defaultHigh),
            status.widthAnchor.constraint(lessThanOrEqualTo: controls.widthAnchor),
            preferred(status.widthAnchor.constraint(equalToConstant: 520), .defaultHigh),
            canvas.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            canvas.topAnchor.constraint(equalTo: content.topAnchor),
            canvasBottom
        ])
        window.closePinnedTab = { [weak self] in self?.closePinnedTab() ?? false }
        if owner != nil { updatePermissionControls(); return }
        let menu = NSMenu()
        let item = NSMenuItem(); menu.addItem(item)
        let appMenu = NSMenu(); item.submenu = appMenu
        let close = NSMenuItem(title: "Close Safari Tab", action: #selector(closeTabFromMenu), keyEquivalent: "w")
        close.target = self; appMenu.addItem(close)
        let restore = NSMenuItem(title: "Restore Safari", action: #selector(restoreSelected), keyEquivalent: "."); restore.target = self; appMenu.addItem(restore)
        let inputSettings = NSMenuItem(title: "Mouse and Keyboard Settings…", action: #selector(requestInputPermission), keyEquivalent: "")
        inputSettings.target = self; appMenu.addItem(inputSettings)
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Quit Minimalism for Safari", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        NSApp.mainMenu = menu
        let itemMenu = NSMenu()
        itemMenu.autoenablesItems = false
        let show = itemMenu.addItem(withTitle: "Show Minimalism for Safari", action: #selector(showViewer), keyEquivalent: "")
        show.target = self
        enableItem.title = "Use Minimal Window"
        enableItem.target = self; enableItem.action = #selector(toggleViewer)
        itemMenu.addItem(enableItem)
        autoItem.title = "Automatically Use with Safari"
        autoItem.target = self; autoItem.action = #selector(toggleAutomatic)
        autoItem.state = automatic ? .on : .off
        itemMenu.addItem(autoItem)
        loginItem.target = self; loginItem.action = #selector(toggleLogin)
        itemMenu.addItem(loginItem)
        let testing = CommandLine.arguments.contains("--self-test-onboarding")
        if installed && !testing && !UserDefaults.standard.bool(forKey: "OfferedLoginItem") {
            do {
                if SMAppService.mainApp.status == .notRegistered { try SMAppService.mainApp.register() }
                UserDefaults.standard.set(true, forKey: "OfferedLoginItem")
            } catch { diagnostic("login item registration: " + error.localizedDescription) }
        }
        refreshLoginItem()
        itemMenu.addItem(.separator())
        let quit = itemMenu.addItem(withTitle: "Quit Minimalism for Safari", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        tray = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        tray?.button?.image = NSImage(systemSymbolName: "rectangle.inset.filled", accessibilityDescription: "Minimalism for Safari")
        tray?.button?.toolTip = "Minimalism for Safari"
        tray?.menu = itemMenu
        updatePermissionControls()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                if NSApp.isActive { self?.updatePermissionControls() }
                self?.refreshLoginItem()
                if !testing, NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.Safari" {
                    self?.followSafari(raise: false)
                }
            }
        }
        let returning = UserDefaults.standard.bool(forKey: "CompletedMinimalSetup") ||
            UserDefaults.standard.string(forKey: "PinnedViewerFrame") != nil
        if !testing && (!installed || !returning) { showViewer() }
        if !testing {
            notifications.addObserver(self, selector: #selector(applicationActivated(_:)),
                                      name: NSWorkspace.didActivateApplicationNotification, object: nil)
        }
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume(); signalSources.append(source)
        }
        if !testing && installed {
            if CommandLine.arguments.contains("--verify-session") { beginBrowsing() }
            else if returning, NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.Safari" { followSafari() }
        }
        if CommandLine.arguments.contains("--verify-menu-cycle") { Task { await verifyMenuCycle() } }
        diagnostic("viewer window ready id=\(window.windowNumber) visible=\(window.isVisible)")
    }
    private func verifyMenuCycle() async {
        let original = window.frame
        let number = window.windowNumber
        await startTask?.value
        guard active, window.frame == original, enableItem.state == .on else { diagnostic("FAIL automatic start or placement"); return }
        toggleViewer()
        await startTask?.value
        guard !active, !controls.isHidden, window.frame == original, enableItem.state == .off else { diagnostic("FAIL menu disable or placement"); return }
        toggleViewer()
        await startTask?.value
        guard active, window.windowNumber == number, window.frame == original, enableItem.state == .on else { diagnostic("FAIL menu re-enable or placement"); return }
        diagnostic("PASS automatic launch and menu off/on in one window at \(NSStringFromRect(original))")
    }
    @objc func beginBrowsing() {
        // The hero gives way to setup in place; the window keeps its size.
        if !showingSetup, window.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.22
            controls.layer?.add(fade, forKey: "setup")
        }
        showingSetup = true
        continueAfterPermissions = installed && !CommandLine.arguments.contains("--self-test-onboarding")
        updatePermissionControls()
    }

    func updatePermissionControls() {
        guard screenPermission != nil, controls != nil else { return }
        welcome.isHidden = showingSetup || active || busy || !canvas.isHidden
        controls.isHidden = !welcome.isHidden || active
        startButton.title = "Open in Minimalism"
        if !showingSetup {
            permissionRows.isHidden = true
            dragHelp.isHidden = true
            status.isHidden = true
            enableItem.state = .off
            enableItem.isEnabled = installed && !busy
            startButton.isHidden = true
            return
        }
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
        status.isHidden = installed && ready && lastFailure == nil && !busy
        enableItem.state = active ? .on : .off
        enableItem.isEnabled = installed && !busy
        if !installed {
            status.stringValue = "Install first: drag Minimalism for Safari into Applications, then open that copy. Permissions are requested from the installed app."
        }
        if continueAfterPermissions && ready && !busy && !active {
            continueAfterPermissions = false
            start()
        }
    }
    private var selectedSession: App {
        sessions.first { $0.window === NSApp.keyWindow } ?? lastFocusedID.flatMap { session(for: $0) } ?? self
    }
    @objc private func showViewer() {
        if owner == nil, selectedSession !== self { selectedSession.showViewer(); return }
        window.deminiaturize(nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    @objc private func applicationActivated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == "com.apple.Safari" else { return }
        followSafari()
    }

    private func followSafari(raise: Bool = true) {
        guard installed, automatic, !followPaused, !busy, !closing, !displaysAsleep,
              UserDefaults.standard.bool(forKey: "CompletedMinimalSetup") ||
                UserDefaults.standard.string(forKey: "PinnedViewerFrame") != nil else { return }
        guard sessions.allSatisfy({ !$0.busy }),
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let raw = axValue(AXUIElementCreateApplication(pid), "AXFocusedWindow") else { return }
        let focused = raw as! AXUIElement
        var id: CGWindowID = 0
        guard axValue(focused, "AXSubrole") as? String == "AXStandardWindow",
              _AXUIElementGetWindow(focused, &id) == .success, id != 0 else { return }
        let changed = lastFocusedID != id
        lastFocusedID = id
        if changed, skippedID != id { skippedID = nil }
        if let existing = session(for: id) {
            if raise || changed { existing.window.deminiaturize(nil); existing.window.orderFront(nil) }
            return
        }
        guard skippedID != id else { return }
        // Safari also exposes utility windows through AX. Only wrap browser documents.
        guard NSAppleScript(source: "tell application id \"com.apple.Safari\" to get count of tabs of window id " + String(id))?.executeAndReturnError(nil).int32Value ?? 0 > 0 else { return }
        skippedID = id
        if active {
            makeChild(for: id).start()
            return
        }
        requestedID = id
        if CGPreflightScreenCaptureAccess() && AXIsProcessTrusted() { beginBrowsing() }
        else { showViewer() }
    }

    @objc private func toggleViewer() {
        let selected = selectedSession
        followPaused = selected.active
        if selected.active { selected.stop() }
        else { showViewer(); beginBrowsing() }
    }
    @objc private func toggleAutomatic() {
        let enabled = !automatic
        UserDefaults.standard.set(enabled, forKey: "AutoPinSafari")
        autoItem.state = enabled ? .on : .off
        followPaused = !enabled
        if !enabled { continueAfterPermissions = false }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showViewer()
        if !flag && showingSetup && automatic && !busy && !active { beginBrowsing() }
        return false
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
                status.stringValue = "Screen Recording denied. In Settings use + to add this app from its installed location and enable it. Relaunch if macOS asks."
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
        status.stringValue = "Enable Minimalism for Safari in Accessibility, then return here and click Start."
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
            status.stringValue = "In \(pane), select Minimalism for Safari and allow it to control Safari. Then return and click Open in Minimalism."
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                if !NSWorkspace.shared.open(url) {
                    status.stringValue = "Open System Settings → Privacy & Security → \(pane) and select Minimalism for Safari."
                }
            }
        }
        updatePermissionControls()
    }
    @objc func permissionsHelp() {
        let alert = NSAlert()
        alert.messageText = "Allow Minimalism for Safari manually"
        alert.informativeText = "In System Settings → Privacy & Security, add Minimalism for Safari to Screen & System Audio Recording (Screen Recording on older macOS) and Accessibility. Relaunch this app if macOS asks. This app does not change those settings."
        alert.runModal()
    }
    @objc func start() {
        guard installed, !busy, !active else { return }
        guard AXIsProcessTrusted() else {
            updatePermissionControls()
            status.stringValue = "Allow the remaining permissions before pinning Safari."
            return
        }
        lastFailure = nil
        diagnostic("pin requested")
        busy = true; enableItem.isEnabled = false; startButton.isEnabled = false
        status.stringValue = "Opening Safari in this window…"
        status.isHidden = false
        startTask = Task { @MainActor in
            do { try await setup() }
            catch { diagnostic("startup error: \(error.localizedDescription)"); await restore()
                if !(error is CancellationError) {
                    lastFailure = error.localizedDescription
                    status.stringValue = error.localizedDescription
                }
            }
            busy = false; updatePermissionControls(); scheduleViewportResize()
            if !active { discardChild() }
            if active, CommandLine.arguments.contains("--verify-visual-chrome") { await verifyVisualSidebar() }
            if active, CommandLine.arguments.contains("--verify-recovery") { await verifyRecovery() }
        }
    }
    private func verifyVisualSidebar() async {
        guard let hover else { return }
        hover.testing = true
        defer { tabsScroll.layer?.transform = CATransform3DIdentity; hover.request(false); hover.testing = false }
        hover.request(true)
        try? await Task.sleep(nanoseconds: 600_000_000)
        await visualTask?.value
        visualEpoch &+= 1
        let before = visualRepairs
        auditVisualChrome()
        await visualTask?.value
        guard before == visualRepairs else { diagnostic("FAIL visual sidebar baseline"); return }
        tabsScroll.wantsLayer = true
        tabsScroll.layer?.transform = CATransform3DMakeTranslation(40, 0, 0)
        try? await Task.sleep(nanoseconds: 300_000_000)
        visualEpoch &+= 1
        auditVisualChrome()
        await visualTask?.value
        diagnostic(visualRepairs == before + 1 && CATransform3DIsIdentity(tabsScroll.layer!.transform)
                   ? "PASS visual sidebar detected and repaired injected 40-point displacement"
                   : "FAIL visual sidebar displacement")
    }
    private var rejectNextTestResize = false
    private func verifyRecovery() async {
        for _ in 0..<40 {
            if resizeTask == nil && canvas.displayBounds.size == viewportSize(captureSize) { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let original = window.frame
        let viewport = canvas.displayBounds
        rejectNextTestResize = true
        window.setContentSize(NSSize(width: original.width > 800 ? original.width - 64 : original.width + 64, height: original.height))
        await resizeTask?.value
        guard !rejectNextTestResize, active, window.frame.size == original.size, canvas.displayBounds == viewport else {
            diagnostic("FAIL resize rollback verification"); return
        }
        window.setFrame(original, display: true)
        diagnostic("PASS rejected resize restored working dimensions with Safari pinned")
        guard let hover, let id = canvas.targetWindowID else { return }
        let token = UUID().uuidString
        let html = "<!doctype html><meta name='color-scheme' content='light'><title>" + token + "</title><style>*{margin:0}header{height:96px;background:magenta}body{background:navy;height:500vh}</style><header></header><script>onload=()=>{scrollTo(0,600);setTimeout(()=>{if(scrollY>0)document.title+='-scrolled';scrollTo(0,0)},300)}</script>"
        let url = "data:text/html;base64," + Data(html.utf8).base64EncodedString()
        func script(_ body: String) -> NSAppleEventDescriptor? {
            NSAppleScript(source: "tell application id \"com.apple.Safari\" to tell window id \(id)\n" + body + "\nend tell")?.executeAndReturnError(nil)
        }
        let previous = script("get index of current tab")?.int32Value ?? 1
        _ = script("set current tab to (make new tab at end of tabs with properties {URL:\"\(url)\"})")
        hover.tick(nil)
        hover.testing = true
        defer {
            hover.request(false)
            hover.testing = false
            _ = script("repeat with t in (tabs whose name starts with \"\(token)\")\nclose t\nend repeat\nset current tab to tab \(previous)")
        }
        let fixedDisplay = canvas.displayBounds
        let fixedFrame = window.frame
        for _ in 0..<30 {
            if script("get name of current tab")?.stringValue == token + "-scrolled" { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard script("get name of current tab")?.stringValue == token + "-scrolled",
              canvas.displayBounds == fixedDisplay, window.frame == fixedFrame else {
            diagnostic("FAIL scrolling changed viewport or fixture did not scroll"); return
        }
        diagnostic("PASS scrolling Safari page preserved viewer and virtual display dimensions")
        var baseline: [Bool: [Bool]] = [:]
        do {
            for phase in ["before", "after"] {
                if phase == "after" {
                    displaySleeping()
                    displayAwake()
                    await wakeTask?.value
                    await promotion?.value
                    guard stream != nil, displayCapture == nil, active else { throw Failure.message("primary capture unavailable") }
                }
                for panel in [false, true] {
                    hover.request(panel)
                    try await Task.sleep(nanoseconds: 650_000_000)
                    let content = try await SCShareableContent.current
                    guard let target = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else { throw Failure.message("viewer screenshot unavailable") }
                    let config = captureConfiguration(CGRect(origin: .zero, size: window.frame.size))
                    config.ignoreShadowsSingleWindow = true
                    let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: target), configuration: config)
                    // Compare a vertical section through the colored header and into the
                    // page body. It must start in the header and cross the same boundary.
                    let column = image.cropping(to: CGRect(x: image.width / 2, y: 0, width: 1, height: 300))!
                    let bitmap = NSBitmapImageRep(cgImage: column)
                    let profile = stride(from: 4, to: 300, by: 4).map { y in
                        guard let pixel = bitmap.colorAt(x: 0, y: y)?.usingColorSpace(.sRGB) else { return false }
                        return pixel.redComponent > 0.8 && pixel.blueComponent > 0.8 && pixel.greenComponent < 0.4
                    }
                    guard profile.first == true, profile.last == false,
                          baseline[panel].map({ $0 == profile }) ?? true else {
                        diagnostic("sample colors \([4, 24, 80, 180, 280].map { String(describing: bitmap.colorAt(x: 0, y: $0)?.usingColorSpace(.sRGB)) })")
                        throw Failure.message("rendered header mismatch \(phase) wake, sidebar open=\(panel)")
                    }
                    baseline[panel] = profile
                    diagnostic("PASS screenshot page header \(phase) wake, sidebar open=\(panel)")
                }
            }
            diagnostic("PASS simulated wake delivered primary capture and preserved viewer placement: \(NSStringFromRect(window.frame))")
        } catch { diagnostic("FAIL primary capture recovery: \(error.localizedDescription)") }
    }
    func setup() async throws {
        // Ask the capture API before moving Safari or creating any display.
        _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        screenAccessConfirmed = true; updatePermissionControls()
        try Task.checkCancellation()
        let lookup = NSAppleScript(source: """
            tell application "Safari"
                if (count of windows) = 0 then make new document
                set chosen to front window
                set miniaturized of chosen to false
                return id of chosen
            end tell
            """)
        var lookupError: NSDictionary?
        let chosenID = requestedID.map { Int32(bitPattern: $0) } ?? lookup?.executeAndReturnError(&lookupError).int32Value ?? 0
        requestedID = nil
        guard lookupError == nil, chosenID > 0 else {
            throw Failure.message(lookupError == nil ? "Open the Safari window you want to pin." : "Safari could not identify its front window. Check Safari access in System Settings → Privacy & Security → Automation.")
        }
        guard let safari = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").first else { throw Failure.message("Safari could not be opened.") }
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
        let hostFrame = window.frame
        let viewerSize = hostFrame.size
        let aspect = viewerSize.width / max(viewerSize.height, 1)
        let fits = size.width <= viewerSize.width && size.height <= viewerSize.height
        let minimumHeight = fits ? viewerSize.height : max(900, size.height + 120, (size.width + 80) / aspect)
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
        originalDisplays = originalDisplays.filter { CGDisplayVendorNumber($0.key) != 0x5A1C }
        var bounds = initialBounds
        diagnostic("virtual display \(virtual.displayID) bounds=\(bounds)")
        canvas.displayBounds = bounds; canvas.targetPID = safari.processIdentifier
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        try Task.checkCancellation()
        guard let source = content.displays.first(where: { $0.displayID == virtual.displayID }) else { throw Failure.message("The temporary display is missing from screen capture.") }
        let configuration = captureConfiguration(CGRect(origin: .zero, size: viewerSize))
        let filter = SCContentFilter(display: source, excludingWindows: [])
        var preparedStream: SCStream?
        let preparation = Task.detached(priority: .userInitiated) {
            SCStream(filter: filter, configuration: configuration, delegate: self)
        }
        let delivery = Task { @MainActor in
            let result = await preparation.value
            if !Task.isCancelled { preparedStream = result }
        }
        defer { delivery.cancel() }
        for _ in 0..<25 {
            if preparedStream != nil { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try Task.checkCancellation()
        func moveToVirtualDisplay() async throws {
            AXUIElementPerformAction(target, kAXRaiseAction as CFString)
            try axSet(target, "AXPosition", positionValue(CGPoint(x: bounds.minX + min(40, bounds.width - size.width), y: bounds.minY + min(60, bounds.height - size.height))))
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
        // A timed-out request can still be in flight. Observe the actual fullscreen
        // state before deciding whether the existing button fallback is needed.
        let fullscreenResult = AXUIElementSetAttributeValue(target, "AXFullScreen" as CFString, kCFBooleanTrue)
        if fullscreenResult != .success { diagnostic("fullscreen request returned \(fullscreenResult.rawValue); checking window geometry") }
        func waitForFullScreen() async throws -> Bool {
            for _ in 0..<80 {
                if (axValue(target, "AXFullScreen") as? Bool) == true,
                   let position = pointOf(target), let size = sizeOf(target),
                   bounds.contains(CGPoint(x: position.x + size.width / 2, y: position.y + size.height / 2)),
                   abs(position.x - bounds.minX) < 4, abs(position.y - bounds.minY) < 4,
                   abs(size.height - bounds.height) < 4, abs(size.width - bounds.width) < 4 {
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
        try axSet(target, "AXMain", kCFBooleanTrue)
        let hover = SafariHover(window: target, app: app, bounds: bounds)
        self.hover = hover
        hover.onIcons = { [weak self] visible in
            guard let self else { return }
            visualEpoch &+= 1
            if visible, let id = canvas.targetWindowID {
                tabPreview.show(in: canvas, windowID: id)
            } else { tabPreview.removeFromSuperview() }
        }
        hover.onPanel = { [weak self] visible in
            guard let self else { return }
            if visible, let id = canvas.targetWindowID {
                leftSlide.move(to: 1, at: CACurrentMediaTime())
                if tabsScroll.superview != nil { return }
                tabsScroll.frame = CGRect(x: canvas.panelWidth - 240, y: 0, width: 240, height: canvas.bounds.height)
                tabsScroll.autoresizingMask = [.height]
                tabsScroll.hasVerticalScroller = true
                tabsScroll.scrollerStyle = .overlay
                let document = tabsScroll.documentView ?? NSView(frame: tabsScroll.bounds)
                expandedTabs.show(in: document, windowID: id, expanded: true, snapshot: cachedTabs.flatMap { $0.0 == id ? $0.1 : nil })
                refreshTabs(id)
                guard expandedTabs.superview != nil else { return }
                document.frame.size.height = max(canvas.bounds.height, expandedTabs.fittingSize.height + 4)
                if tabsScroll.documentView !== document { tabsScroll.documentView = document }
                canvas.addSubview(tabsScroll, positioned: .below, relativeTo: slidingTitle)
                document.layoutSubtreeIfNeeded()
                expandedTabs.scrollSelectionIntoView()

            } else {
                leftSlide.move(to: 0, at: CACurrentMediaTime())
                expandedTabs.trackPointer(nil, in: canvas)

            }
        }
        canvas.didReopenTab = { [weak self] in
            guard let self, self.leftSlide.target > 0, let document = self.tabsScroll.documentView,
                  let id = self.canvas.targetWindowID else { return }
            self.reopenRefresh?.cancel()
            let previousCount = self.expandedTabs.tabCount
            self.reopenRefresh = Task { @MainActor [weak self, weak document] in
                for delay: UInt64 in [16, 32, 64, 128, 256, 512] {
                    try? await Task.sleep(nanoseconds: delay * 1_000_000)
                    guard !Task.isCancelled, let self, let document, self.active, self.leftSlide.target > 0,
                          self.tabsScroll.documentView === document else { return }
                    let revision = self.expandedTabs.revision
                    let snapshot = await Task.detached { TabSnapshot.read(id) }.value
                    guard !Task.isCancelled, self.active, self.tabsScroll.documentView === document, self.leftSlide.target > 0 else { return }
                    if revision == self.expandedTabs.revision, let snapshot {
                        self.expandedTabs.show(in: document, windowID: id, expanded: true, snapshot: snapshot)
                    }
                    if self.expandedTabs.tabCount > previousCount {
                        self.expandedTabs.scrollSelectionIntoView()
                        return
                    }
                }
            }
        }
        canvas.closeLeftTab = { [weak self] point in
            guard let self else { return false }
            if tabsScroll.superview != nil, tabsScroll.frame.contains(point) { return expandedTabs.closeAt(point, in: canvas) }
            return tabPreview.superview != nil && tabPreview.closeAt(point, in: canvas)
        }
        canvas.willMiddleClickLink = { [weak self, weak hover] in
            guard let self, let hover, let id = self.canvas.targetWindowID else { return }
            func tabCount() -> Int32? {
                var error: NSDictionary?
                let script = NSAppleScript(source: "tell application id \"com.apple.Safari\" to count tabs of window id \(id)")
                let value = script?.executeAndReturnError(&error).int32Value
                return error == nil ? value : nil
            }
            guard let before = tabCount() else { return }
            Task { @MainActor [weak self, weak hover] in
                for _ in 0..<6 {
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    guard let self, let hover, self.active, self.hover === hover else { return }
                    let after = await Task.detached { TabSnapshot.read(id)?.urls.count }.value
                    guard self.active, self.hover === hover else { return }
                    if let after, after > before { hover.previewNewTab(); return }
                }
            }
        }
        if (owner ?? self).sessions.contains(where: { $0 !== self && $0.active }) {
            hover.savedLayout = nil
        } else if let item = toolbarMenuItem() { savedToolbar = toolbarChecked(item) }
        try hover.setLayout("Separate")
        setToolbarVisible(true)
        // Once Safari is full screen, shrink the monitor to the actual desktop window size.
        // Safari then lays out the page at that size, rather than scaling a larger desktop.
        if bounds.size != viewerSize { bounds = try await resizeDisplay(to: viewerSize) }
        canvas.displayBounds = bounds
        try Task.checkCancellation()
        // Target the captured Safari window as well as its process. The real
        // pointer is over the viewer, so WindowServer hit testing sees another window.
        canvas.targetWindowID = nil
        canvas.pinnedWindow = target
        canvas.refreshInputWindow()
        guard canvas.targetWindowID != nil else {
            throw Failure.message("Safari’s full-screen window is unavailable for input. Try pinning it again.")
        }
        canvas.loggedInputRoutes.removeAll()
        diagnostic("capture input destination=\(canvas.targetWindowID ?? 0)")
        frames.view = canvas
        receivedFrame = false
        frames.onFrame = { [weak self] in self?.receivedFrame = true }
        if let stream = preparedStream {
            self.stream = stream
            try stream.addStreamOutput(frames, type: .screen, sampleHandlerQueue: frameQueue)
            try await stream.startCapture()
        } else {
            try startDisplayCapture(bounds)
        }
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
        updateWindowCorners()
        window.contentMinSize = NSSize(width: 640, height: 480)
        window.setFrame(hostFrame, display: true)
        window.contentResizeIncrements = NSSize(width: 1, height: 1)
        AXUIElementSetMessagingTimeout(app, 0.25)
        AXUIElementSetMessagingTimeout(target, 0.25)
        UserDefaults.standard.set(true, forKey: "CompletedMinimalSetup")
        active = true; canvas.inputEnabled = true; stopButton.isEnabled = true
        safari.activate(options: [])
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvas)
        diagnostic("pinned viewer interactive")
        status.stringValue = "Safari is full screen on the temporary display. Test clicks, scrolling and typing. ⌘. restores Safari. Input forwarding is experimental."
        hover.bounds = bounds
        hover.onToolbar = { [weak self] visible in
            self?.canvas.showsToolbar = visible
            self?.toolbarSlide.move(to: visible ? 1 : 0, at: CACurrentMediaTime())
            self?.refreshToolbarCrop()
        }
        refreshToolbarCrop()
        pointerDisplayLink = canvas.displayLink(target: self, selector: #selector(displayDidRefresh(_:)))
        pointerDisplayLink?.add(to: .main, forMode: .common)
        if CommandLine.arguments.contains("--verify-session"), !verifiedSession {
            verifiedSession = true
            do { try await hover.verify() }
            catch { diagnostic("FAIL hover integration: \(error.localizedDescription)") }
            if CommandLine.arguments.contains("--verify-sidebar-crop") {
                hover.testing = true
                hover.request(true)
                try await Task.sleep(nanoseconds: 220_000_000)
                hover.request(false)
                hover.testing = false
                hover.tick(nil)
                hover.testing = true
                try await Task.sleep(nanoseconds: 220_000_000)
                // Simulate stale capture and overlay geometry after the animations settle.
                canvas.pageInset = (canvas.pageInset ?? canvas.chromeBottom) + 30
                let staleInset = canvas.pageInset
                slidingTitle.isHidden = false
                slidingTitle.setFrameOrigin(.zero)
                refreshToolbarCrop()
                sampleReveals(at: CACurrentMediaTime())
                if let inset = canvas.pageInset, inset != staleInset, slidingTitle.isHidden, slidingTitle.frame.maxY <= 0,
                   canvas.panelWidth == 0, canvas.titleOffset == 0,
                   abs(canvas.sourceRect.minY - canvas.displayBounds.minY - inset) < 0.01 {
                    diagnostic("PASS sidebar dismissal: crop starts at page inset \(inset), toolbar bottom \(canvas.chromeBottom)")
                } else { diagnostic("FAIL sidebar dismissal crop") }
                hover.testing = false
            }
            if CommandLine.arguments.contains("--verify-viewer-improvements") || CommandLine.arguments.contains("--verify-address-session") || CommandLine.arguments.contains("--verify-tab-close") || CommandLine.arguments.contains("--verify-reopen") {
                do { try await verifyAddressInteraction(hover) }
                catch { diagnostic("FAIL address integration: \(error.localizedDescription)") }
            }
        }
        heartbeat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.displaysAsleep, self.wakeTask == nil else { return }
                if NSRunningApplication(processIdentifier: self.canvas.targetPID) == nil { self.stop(); return }
                if self.active, let display = self.display, let id = self.canvas.targetWindowID,
                   !self.maintainPinnedGeometry(id, on: display) { self.stop(); return }
                self.promoteCaptureIfNeeded()
                if self.leftSlide.target > 0 && self.expandedTabs.isScrubbing && !self.deferredHoverHeartbeat {
                    self.deferredHoverHeartbeat = true
                    return
                }
                self.deferredHoverHeartbeat = false
                self.canvas.refreshInputWindow()
                if self.active {
                    if let id = self.canvas.targetWindowID, self.leftSlide.target > 0 || self.cachedTabs == nil { self.refreshTabs(id) }
                    self.hover?.refreshStartPage()
                    self.auditVisualChrome()
                    self.refreshAddressFocus()
                    self.refreshToolbarCrop()
                }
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
    @objc private func restoreSelected() { skippedID = selectedSession.canvas.targetWindowID; selectedSession.stop() }
    @objc func closeTabFromMenu() { _ = selectedSession.closePinnedTab() }

    // Diagnostic mode calls the viewer's click handlers with local coordinates.
    // Text goes directly to the focused test field, never to the global keyboard.
    func verifyAddressInteraction(_ hover: SafariHover) async throws {
        guard let id = canvas.targetWindowID, let app = safariApp, let browser = safariWindow else {
            throw Failure.message("No pinned browser for address check.")
        }
        func script(_ body: String) throws -> NSAppleEventDescriptor {
            var error: NSDictionary?
            let result = NSAppleScript(source: "tell application id \"com.apple.Safari\"\nset w to window id \(id)\n" + body + "\nend tell")?.executeAndReturnError(&error)
            guard error == nil, let result else { throw Failure.message("Test tab operation failed.") }
            return result
        }
        func find(_ node: AXUIElement, _ depth: Int, _ filter: (AXUIElement, String) -> Bool) -> AXUIElement? {
            guard depth < 14, let role = axValue(node, "AXRole") as? String, role != "AXWebArea" || CommandLine.arguments.contains("--verify-middle") else { return nil }
            if filter(node, role) { return node }
            for child in axValue(node, "AXChildren") as? [AXUIElement] ?? [] {
                if let result = find(child, depth + 1, filter) { return result }
            }
            return nil
        }
        func click(_ p: CGPoint) throws {
            guard canvas.sourceRect.contains(p) else { throw Failure.message("Test point outside visible crop.") }
            let r = canvas.imageRect, s = canvas.sourceRect
            let local = CGPoint(x: r.minX + (p.x-s.minX)*r.width/s.width, y: r.minY + (p.y-s.minY)*r.height/s.height)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let e = NSEvent.mouseEvent(with: type, location: canvas.convert(local, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { throw Failure.message("Test event unavailable.") }
                if type == .leftMouseDown { canvas.mouseDown(with: e) } else { canvas.mouseUp(with: e) }
            }
        }
        let previous = try script("return index of current tab of w").int32Value
        let count = try script("return count of tabs of w").int32Value
        hover.testing = true
        defer { hover.testing = false }
        if CommandLine.arguments.contains("--verify-viewer-improvements") {
            hover.request(true)
            defer { hover.request(false) }
            guard let button = expandedTabs.arrangedSubviews.last as? NSButton, button.title == "New Tab" else {
                throw Failure.message("Missing final New Tab button.")
            }
            button.performClick(nil)
            guard try script("return count of tabs of w").int32Value == count + 1,
                  try script("return index of current tab of w").int32Value == count + 1 else {
                throw Failure.message("New Tab did not open at the end of the pinned window.")
            }
            _ = try script("close current tab of w\nset current tab of w to tab \(previous) of w")
            diagnostic("PASS final sidebar button created and selected one tab")
            return
        }
        if CommandLine.arguments.contains("--verify-reopen") {
            let marker = "sidebar-reopen-" + UUID().uuidString
            let url = "data:text/html,<title>" + marker + "</title>"
            defer {
                hover.request(false)
                _ = try? script("repeat with t in (tabs of w whose name is \"\(marker)\")\nclose t\nend repeat\nset current tab of w to tab \(previous) of w")
            }
            _ = try script("set current tab of w to (make new tab at end of tabs of w with properties {URL:\"\(url)\"})")
            for _ in 0..<40 {
                if try script("return name of current tab of w").stringValue == marker { break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            guard try script("return name of current tab of w").stringValue == marker else { throw Failure.message("Reopen fixture failed to load.") }
            _ = try script("close current tab of w")
            hover.request(true)
            guard let document = tabsScroll.documentView, expandedTabs.tabCount == count else { throw Failure.message("Initial sidebar is stale.") }
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let key = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [.command, .shift], timestamp: CACurrentMediaTime(), windowNumber: window.windowNumber, context: nil, characters: "T", charactersIgnoringModifiers: "T", isARepeat: false, keyCode: 17)!
                canvas.forwardKey(key)
            }
            for _ in 0..<60 {
                if expandedTabs.tabCount == count + 1 { break }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            guard tabsScroll.documentView === document, hover.revealed, expandedTabs.tabCount == count + 1,
                  try script("return name of current tab of w").stringValue == marker else { throw Failure.message("Restored tab failed to appear in the open sidebar.") }
            diagnostic("PASS Command-Shift-T restored the disposable tab in the continuously open sidebar")
            return
        }
        if CommandLine.arguments.contains("--verify-tab-close") {
            let url = "about:blank#close-test-" + UUID().uuidString
            let originalToolbar = canvas.showsToolbar, originalProgress = canvas.toolbarProgress
            defer {
                _ = try? script("repeat with t in (tabs of w whose URL is \"\(url)\")\nclose t\nend repeat")
                canvas.updateTopClose(at: nil)
                canvas.showsToolbar = originalToolbar
                canvas.toolbarProgress = originalProgress
                canvas.updateCrop()
            }
            for mode in ["left button", "left middle", "top button", "top middle"] {
                _ = try script("make new tab at end of tabs of w with properties {URL:\"\(url)\"}\nset current tab of w to tab \(previous) of w")
                try await Task.sleep(nanoseconds: 300_000_000)
                guard try script("return URL of last tab of w").stringValue == url else { throw Failure.message("Disposable tab missing.") }
                if mode.hasPrefix("left") {
                    let host = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: CGFloat(count + 1) * 32 + 20))
                    let list = TabPreview()
                    list.show(in: host, windowID: id, expanded: true)
                    host.layoutSubtreeIfNeeded()
                    guard let row = list.arrangedSubviews.last(where: { $0.tag > 0 }) as? NSButton, row.tag == count + 1,
                          let close = row.subviews.compactMap({ $0 as? NSButton }).first else { throw Failure.message("Missing row close control.") }
                    if mode == "left button" {
                        let point = list.convert(NSPoint(x: close.bounds.midX, y: close.bounds.midY), from: close)
                        guard list.hitTest(host.convert(point, from: list)) === close else { throw Failure.message("Row intercepted close button.") }
                        close.performClick(nil)
                    }
                    else {
                        let pt = host.convert(NSPoint(x: row.frame.midX, y: row.frame.midY), from: list)
                        guard list.closeAt(pt, in: host) else { throw Failure.message("Left middle hit missed.") }
                    }
                } else {
                    canvas.showsToolbar = true
                    canvas.toolbarProgress = 1
                    refreshToolbarCrop()
                    let rows = canvas.horizontalTabs()
                    guard rows.count == count + 1, let rect = rows.last?.1, rect.width > 0 else { throw Failure.message("Disposable top tab unavailable.") }
                    let r = canvas.imageRect, src = canvas.sourceRect
                    let local = CGPoint(x: r.minX + (rect.midX-src.minX)*r.width/src.width, y: r.minY + (rect.midY-src.minY)*r.height/src.height)
                    if mode == "top button" {
                        canvas.updateTopClose(at: local)
                        guard let button = canvas.subviews.compactMap({ $0 as? NSButton }).first(where: { $0.toolTip == "Close tab" }) else { throw Failure.message("Top close control missing.") }
                        button.performClick(nil)
                    } else {
                        canvas.updateMiddlePointer(at: local, overViewer: true, pressed: true)
                        canvas.updateMiddlePointer(at: local, overViewer: true, pressed: false)
                    }
                }
                guard try script("return count of tabs of w").int32Value == count,
                      try script("return count of (tabs of w whose URL is \"\(url)\")").int32Value == 0,
                      try script("return index of current tab of w").int32Value == previous else {
                    throw Failure.message("Failed disposable tab close via " + mode)
                }
                diagnostic("PASS closing background tab via " + mode)
            }
            return
        }
        if !CommandLine.arguments.contains("--verify-middle") {
        for populated in [true, false] {
            let setup = populated ? " with properties {URL:\"https://example.com/\"}" : ""
            _ = try script("set t to make new tab at end of tabs of w" + setup + "\nset current tab of w to t")
            defer {
                _ = try? script("if (count of tabs of w) is \(count+1) and (index of current tab of w) is \(count+1) then\nclose current tab of w\nset current tab of w to tab \(previous) of w\nend if")
            }
            try await Task.sleep(nanoseconds: 900_000_000)
            if !populated {
                hover.testing = false
                hover.tick(nil)
                hover.testing = true
                for _ in 0..<12 {
                    hover.refreshStartPage()
                    if (try? hover.verifyIconStrip()) != nil { break }
                    try await Task.sleep(nanoseconds: 150_000_000)
                }
                try hover.verifyIconStrip()
            }
            canvas.showsToolbar = true
            refreshToolbarCrop()
            guard let field = find(browser, 0, { node, role in
                guard ["AXTextField","AXComboBox"].contains(role), let p = pointOf(node), let z = sizeOf(node) else { return false }
                return z.width > 50 && p.y < canvas.displayBounds.minY + canvas.chromeBottom
            }), let p = pointOf(field), let z = sizeOf(field) else { throw Failure.message("No visible Safari address field.") }
            try click(CGPoint(x:p.x+z.width/2,y:p.y+z.height/2))
            try await Task.sleep(nanoseconds: 250_000_000)
            guard axValue(field,"AXFocused") as? Bool == true else { throw Failure.message("Click did not focus Safari address field.") }
            diagnostic("PASS address click populated=\(populated)")
            var range = CFRange(location: 0, length: (axValue(field,"AXValue") as? String ?? "").utf16.count)
            try axSet(field,"AXSelectedTextRange",AXValueCreate(.cfRange,&range)!)
            try axSet(field,"AXSelectedText","wikipedia" as CFString)
            try await Task.sleep(nanoseconds: 800_000_000)
            guard (axValue(field,"AXValue") as? String ?? "").lowercased().contains("wikipedia") else { throw Failure.message("Address text was not entered.") }
            diagnostic("PASS native address text populated=\(populated)")
            var match: AXUIElement?
            for _ in 0..<20 {
                let windows = axValue(app,"AXWindows") as? [AXUIElement] ?? []
                for w in windows {
                    match = find(w,0,{ node,role in
                        guard !["AXTextField","AXComboBox","AXWindow","AXToolbar"].contains(role), let pos = pointOf(node), let size = sizeOf(node), size.height > 0, size.height < 100, pos.y >= p.y+z.height, canvas.sourceRect.contains(pos) else { return false }
                        return ["AXTitle","AXDescription","AXValue"].contains { (axValue(node,$0) as? String ?? "").lowercased().contains("wikipedia.org") }
                    })
                    if match != nil { break }
                }
                if match != nil { break }
                try await Task.sleep(nanoseconds: 150_000_000)
            }
            guard let match, let mp = pointOf(match), let mz = sizeOf(match) else { throw Failure.message("No identifiable Wikipedia site suggestion.") }
            try click(CGPoint(x:mp.x+mz.width/2,y:mp.y+mz.height/2))
            var navigated = false
            for _ in 0..<30 {
                try await Task.sleep(nanoseconds: 150_000_000)
                let host = URL(string: try script("return URL of current tab of w").stringValue ?? "")?.host ?? ""
                if host == "wikipedia.org" || host.hasSuffix(".wikipedia.org") { navigated = true; break }
            }
            guard navigated else { throw Failure.message("Suggestion click did not navigate.") }
            diagnostic("PASS site suggestion navigation populated=\(populated)")
        }
        }
        if CommandLine.arguments.contains("--verify-middle") {
            let html = "<body style='height:5000px;padding:100px'><a href='https://example.org/#viewer-middle'>Middle check</a></body>"
            let url = "data:text/html;base64," + Data(html.utf8).base64EncodedString()
            _ = try script("set t to make new tab at end of tabs of w with properties {URL:\"\(url)\"}\nset current tab of w to t")
            defer {
                _ = try? script("repeat with i from (count of tabs of w) to 1 by -1\nset u to URL of tab i of w\nif u is \"\(url)\" or u is \"https://example.org/#viewer-middle\" then close tab i of w\nend repeat\nset current tab of w to tab \(previous) of w")
            }
            try await Task.sleep(nanoseconds: 800_000_000)
            guard let link = find(browser,0,{ el,r in r == "AXLink" && (axValue(el,"AXURL") as? URL)?.fragment == "viewer-middle" }),
                  let origin = pointOf(link), let size = sizeOf(link) else { throw Failure.message("Middle-click fixture link missing.") }
            let r = canvas.imageRect, src = canvas.sourceRect
            func local(_ p: CGPoint) -> CGPoint {
                CGPoint(x:r.minX+(p.x-src.minX)*r.width/src.width,y:r.minY+(p.y-src.minY)*r.height/src.height)
            }
            let page = local(CGPoint(x:src.midX,y:src.midY))
            canvas.updateMiddlePointer(at: page, overViewer: true, pressed: true)
            canvas.updateMiddlePointer(at: page, overViewer: true, pressed: false)
            for _ in 0..<12 {
                try await Task.sleep(nanoseconds: 30_000_000)
                canvas.updateMiddlePointer(at: CGPoint(x:page.x,y:page.y+40), overViewer:true, pressed:false)
            }
            canvas.updateMiddlePointer(at:page,overViewer:true,pressed:true)
            canvas.updateMiddlePointer(at:page,overViewer:true,pressed:false)
            guard let scrolled = pointOf(link), scrolled.y < origin.y - 2 else { throw Failure.message("Middle autoscroll did not move page.") }
            diagnostic("PASS middle autoscroll moved Safari content")
            try await Task.sleep(nanoseconds: 350_000_000)
            let stablePosition = pointOf(link)
            let frameBeforePreview = canvas.displayBounds
            let point = local(CGPoint(x:scrolled.x+size.width/2,y:scrolled.y+size.height/2))
            hover.testing = false
            hover.tick(canvas.mapped(point))
            hover.testing = true
            canvas.updateMiddlePointer(at:point,overViewer:true,pressed:true)
            canvas.updateMiddlePointer(at:point,overViewer:true,pressed:false)
            try await Task.sleep(nanoseconds: 600_000_000)
            guard try script("return count of (tabs of w whose URL is \"https://example.org/#viewer-middle\")").int32Value == 1 else { throw Failure.message("Middle link did not open tab.") }
            try hover.verifyIconStrip()
            guard tabPreview.superview === canvas, !tabPreview.arrangedSubviews.isEmpty,
                  canvas.displayBounds == frameBeforePreview, pointOf(link) == stablePosition else {
                throw Failure.message("Preview attached=\(tabPreview.superview === canvas), icons=\(tabPreview.arrangedSubviews.count), viewport=\(canvas.displayBounds == frameBeforePreview), before=\(String(describing: stablePosition)), after=\(String(describing: pointOf(link))).")
            }
            diagnostic("PASS middle-click preview visible with unchanged page link position and viewport")
            try await Task.sleep(nanoseconds: 2600_000_000)
            hover.refreshStartPage()

        }
    }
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
                ? "Allow Minimalism for Safari to control Safari in System Settings → Privacy & Security → Automation."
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

    private var cachedToolbarMenu: AXUIElement?
    func toolbarMenuItem() -> AXUIElement? {
        if let item = cachedToolbarMenu, axValue(item, "AXEnabled") != nil { return item }
        cachedToolbarMenu = safariApp.flatMap { safariMenuItem($0, menuTitle: "View", itemTitle: "Always Show Toolbar in Full Screen") }
        return cachedToolbarMenu
    }

    func toolbarChecked(_ item: AXUIElement) -> Bool? {
        var mark: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(item, "AXMenuItemMarkChar" as CFString, &mark)
        guard status == .success || status == .noValue else { return nil }
        return !((mark as? String) ?? "").isEmpty
    }
    func setToolbarVisible(_ visible: Bool) {
        guard let item = toolbarMenuItem(), axValue(item, "AXEnabled") as? Bool == true,
              let checked = toolbarChecked(item), checked != visible else { return }
        AXUIElementPerformAction(item, kAXPressAction as CFString)
    }
    private func refreshAddressFocus() {
        guard let app = safariApp, let target = safariWindow,
              let raw = axValue(app, "AXFocusedUIElement") else { return }
        let field = raw as! AXUIElement
        let role = axValue(field, "AXRole") as? String
        var inToolbar = false
        if role == "AXTextField" || role == "AXComboBox" {
            var current = field
            for _ in 0..<16 {
                if axValue(current, "AXRole") as? String == "AXToolbar" { inToolbar = true }
                if CFEqual(current, target) { break }
                guard let parent = axValue(current, "AXParent") else { inToolbar = false; break }
                current = parent as! AXUIElement
            }
            inToolbar = inToolbar && CFEqual(current, target)
        }
        if inToolbar {
            if !canvas.ignoreAddressFocus { canvas.addressEditing = true }
        } else if role != nil {
            canvas.ignoreAddressFocus = false
            if role == "AXWebArea" || role == "AXWindow" { canvas.addressEditing = false }
        }
    }
    private var toolbarFilterTask: Task<Void, Never>?
    private var excludedToolbarID: CGWindowID?
    private func updateToolbarFilter(_ group: AXUIElement, bounds: CGRect) {
        guard let stream, let display, let pinnedID = canvas.targetWindowID, !bounds.isEmpty else { return }
        let hide = !canvas.showsToolbar
        var id: CGWindowID = 0
        if hide {
            _ = _AXUIElementGetWindow(group, &id)
            if id == pinnedID || id == 0 {
                // Fullscreen Safari attaches the toolbar to a separate window when
                // the system menu bar drops down over the virtual display.
                let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? []
                id = windows.lazy.compactMap { item -> CGWindowID? in
                    guard (item[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == self.canvas.targetPID,
                          let n = (item[kCGWindowNumber as String] as? NSNumber)?.uint32Value, n != pinnedID,
                          let raw = item[kCGWindowBounds as String] as? [String: Any],
                          let frame = CGRect(dictionaryRepresentation: raw as CFDictionary),
                          abs(frame.minY - bounds.minY) < 2, abs(frame.height - bounds.height) < 2,
                          abs(frame.minX - bounds.minX) < 2, abs(frame.width - bounds.width) < 2 else { return nil }
                    return n
                }.first ?? 0
            }
        }
        let wanted: CGWindowID? = id == 0 ? nil : id
        guard excludedToolbarID != wanted, toolbarFilterTask == nil else { return }
        toolbarFilterTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { toolbarFilterTask = nil }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard !Task.isCancelled, self.stream === stream, let source = content.displays.first(where: { $0.displayID == display.displayID }) else { return }
                let excluded = content.windows.filter { $0.windowID == wanted }
                guard wanted == nil || !excluded.isEmpty else { return }
                try await stream.updateContentFilter(SCContentFilter(display: source, excludingWindows: excluded))
                excludedToolbarID = wanted
                if canvas.showsToolbar == hide { refreshToolbarCrop() }
            } catch { diagnostic("Toolbar capture filter update failed: \(error.localizedDescription)") }
        }
    }
    private var visualRepairs = 0
    private var visualEpoch = 0
    private var auditedEpoch = -1
    private var visualTask: Task<Void, Never>?
    private var lastLeftLabels: [ChromeAnchor] = []
    private var lastTopLabels: [ChromeAnchor] = []
    private var lastIcons: [IconSample] = []

    private func auditVisualChrome() {
        guard active, window.isVisible, !window.isMiniaturized, visualTask == nil,
              auditedEpoch != visualEpoch else { return }
        let epoch = visualEpoch
        let number = CGWindowID(window.windowNumber)
        let size = canvas.bounds.size
        let panel = leftSlide.target > 0
        let icons = tabPreview.superview != nil
        let top = canvas.showsToolbar
        let rows = panel ? expandedTabs : tabPreview
        var labels: [ChromeAnchor] = []
        var samples: [IconSample] = []
        if panel || icons {
            for case let row as NSButton in rows.arrangedSubviews where row.tag > 0 {
                guard let cell = row.cell else { continue }
                let rect = row.convert(row.bounds, to: canvas)
                guard rect.midY > 10, rect.midY < min(600, size.height - 10) else { continue }
                if panel { labels.append(ChromeAnchor(text: row.title, center: CGPoint(x: 5, y: rect.midY))) }
                let icon = cell.imageRect(forBounds: row.bounds)
                guard !icon.isEmpty, let rep = row.bitmapImageRepForCachingDisplay(in: row.bounds) else { continue }
                row.cacheDisplay(in: row.bounds, to: rep)
                guard let image = rep.cgImage else { continue }
                let scale = CGFloat(image.width) / row.bounds.width
                let y = row.isFlipped ? icon.midY : row.bounds.height - icon.midY
                let patch = CGRect(x: (icon.midX - 8) * scale, y: (y - 8) * scale, width: 16 * scale, height: 16 * scale)
                if let crop = image.cropping(to: patch) {
                    samples.append(IconSample(center: CGPoint(x: 5 + icon.midX, y: rect.midY), pixels: IconSample.grayscale(crop)))
                }
                if samples.count >= 12 { break }
            }
            lastLeftLabels = labels
            lastIcons = samples
        } else { labels = lastLeftLabels; samples = lastIcons }
        let measuredTop = canvas.horizontalTabs().compactMap { node, frame -> ChromeAnchor? in
            guard frame.width > 40, let name = (axValue(node, "AXTitle") as? String) ?? (axValue(node, "AXDescription") as? String) else { return nil }
            let rect = canvas.imageRect, src = canvas.sourceRect
            return ChromeAnchor(text: name, center: CGPoint(x: rect.minX + (frame.midX - src.minX) * rect.width / src.width,
                                                            y: rect.minY + (frame.midY - src.minY) * rect.height / src.height))
        }
        if !measuredTop.isEmpty { lastTopLabels = measuredTop }
        let topLabels = measuredTop.isEmpty ? lastTopLabels : measuredTop
        visualTask = Task { @MainActor in
            defer { visualTask = nil }
            @MainActor func current() -> Bool { !Task.isCancelled && active && !displaysAsleep && visualEpoch == epoch }
            do {
                let content = try await SCShareableContent.current
                guard current(), let target = content.windows.first(where: { $0.windowID == number }) else { return }
                let config = SCStreamConfiguration()
                config.width = Int(size.width); config.height = Int(size.height)
                config.ignoreShadowsSingleWindow = true; config.showsCursor = false
                let filter = SCContentFilter(desktopIndependentWindow: target)
                func inspect() async throws -> Set<ChromeFault> {
                    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                    return try await Task.detached(priority: .utility) { [labels, samples] in
                        var faults = Set<ChromeFault>()
                        if topLabels.count >= 2 {
                            let horizontal = try VisualChrome.words(image, region: CGRect(x: 0, y: 0, width: size.width, height: min(160, size.height)))
                            if VisualChrome.displaced(topLabels, observed: horizontal, hidden: !top, horizontal: true) { faults.insert(.top) }
                        }
                        if !labels.isEmpty {
                            let vertical = try VisualChrome.words(image, region: CGRect(x: 0, y: 0, width: min(280, size.width), height: min(600, size.height)), leadingEdge: true)
                            if CommandLine.arguments.contains("--verify-visual-chrome"), panel {
                                let indexed = labels.compactMap { a in vertical.first { $0.text.lowercased().contains(a.text.lowercased().prefix(8)) } }
                                diagnostic("visual OCR labels=\(labels.count) words=\(vertical.count) matches=\(indexed.count) leading=\(indexed.prefix(4).map { Int($0.center.x) })")
                            }
                            if VisualChrome.displaced(labels, observed: vertical, hidden: !panel, horizontal: false) { faults.insert(.left) }
                        }
                        guard samples.count >= 3, !faults.contains(.left) else { return faults }
                        func threeIconsMatch(dx: CGFloat = 0, dy: CGFloat = 0) -> Bool {
                            samples.lazy.filter { $0.matches(image, offset: dy, dx: dx) }.prefix(3).count == 3
                        }
                        if panel || icons {
                            if threeIconsMatch() { return faults }
                            for dx in stride(from: -48, through: 64, by: 2) where abs(dx) >= 12 {
                                if threeIconsMatch(dx: CGFloat(dx)) { faults.insert(.left); return faults }
                            }
                        }
                        for offset in stride(from: -56, through: 56, by: 2) where (!panel && !icons) || abs(offset) >= 12 {
                            if threeIconsMatch(dy: CGFloat(offset)) { faults.insert(.left); break }
                        }
                        return faults
                    }.value
                }
                let first = try await inspect()
                guard current() else { return }
                auditedEpoch = epoch
                guard !first.isEmpty else { return }
                try await Task.sleep(nanoseconds: 180_000_000)
                guard current() else { return }
                let confirmed = first.intersection(try await inspect())
                guard current(), !confirmed.isEmpty else { return }
                visualRepairs &+= 1
                if confirmed.contains(.top) { excludedToolbarID = CGWindowID.max; refreshToolbarCrop() }
                if confirmed.contains(.left) {
                    if panel { tabsScroll.setFrameOrigin(.zero); tabsScroll.layer?.transform = CATransform3DIdentity }
                    else { tabsScroll.removeFromSuperview(); if !icons { tabPreview.removeFromSuperview() } }
                    canvas.layoutSubtreeIfNeeded()
                }
                sampleReveals(at: CACurrentMediaTime())
                canvas.updateCrop()
                canvas.needsDisplay = true
                try await Task.sleep(nanoseconds: 250_000_000)
                guard current() else { return }
                let residual = try await inspect().intersection(confirmed)
                if current() { diagnostic(residual.isEmpty ? "visual chrome realigned" : "visual chrome mismatch persisted after one repair") }
            } catch { if current() { auditedEpoch = epoch; diagnostic("visual chrome check unavailable") } }
        }
    }
    func refreshToolbarCrop() {
        guard let target = safariWindow else { return }
        // Safari may retain the AX toolbar group while its fullscreen toolbar
        // is hidden, particularly after changing layouts or resizing the display.
        if canvas.showsToolbar, axValue(target, "AXMain") as? Bool == true {
            setToolbarVisible(true)
        }
        let children = axValue(target, "AXChildren") as? [AXUIElement] ?? []
        if let group = children.first(where: { axValue($0, "AXRole") as? String == "AXGroup" &&
            (axValue($0, "AXChildren") as? [AXUIElement] ?? []).contains { axValue($0, "AXRole") as? String == "AXToolbar" } }),
           let position = pointOf(group), let size = sizeOf(group), size.height > 0 {
            updateToolbarFilter(group, bounds: CGRect(origin: position, size: size))
            canvas.menuHeight = max(0, position.y - canvas.displayBounds.minY)
            canvas.chromeBottom = max(0, position.y + size.height - canvas.displayBounds.minY)
        }
        // The fullscreen toolbar group can extend below the top of Safari's page
        // viewport. Use the browser scroll area, which stays fixed as the page scrolls.
        func viewportTop(_ node: AXUIElement, depth: Int) -> CGFloat? {
            guard depth < 6, let role = axValue(node, "AXRole") as? String else { return nil }
            if role == "AXScrollArea" {
                guard let p = pointOf(node), let size = sizeOf(node),
                      abs(size.width - canvas.displayBounds.width) <= 2, size.height > 0 else { return nil }
                let top = p.y - canvas.displayBounds.minY
                return (0..<canvas.displayBounds.height).contains(top) ? top : nil
            }
            guard ["AXSplitGroup", "AXTabGroup", "AXGroup"].contains(role) else { return nil }
            for child in axValue(node, "AXChildren") as? [AXUIElement] ?? [] {
                if let top = viewportTop(child, depth: depth + 1) { return top }
            }
            return nil
        }
        if calibratedPageInset == nil, let split = children.first(where: { axValue($0, "AXRole") as? String == "AXSplitGroup" }),
           let inset = viewportTop(split, depth: 0) {
            calibratedPageInset = inset
            if chromeAllowance == 0 { chromeAllowance = inset; scheduleViewportResize() }
        }
        canvas.pageInset = calibratedPageInset
        canvas.updateCrop()
    }
    private func updateWindowCorners() {
        let borderless = !window.styleMask.contains(.titled)
        window.isOpaque = !borderless
        window.backgroundColor = borderless ? .clear : .windowBackgroundColor
        if let content = window.contentView {
            content.wantsLayer = true
            content.layer?.cornerCurve = .continuous
            content.layer?.cornerRadius = borderless ? 16 : 0
            content.layer?.masksToBounds = borderless
        }
        window.invalidateShadow()
    }
    func setViewerTitleBarVisible(_ visible: Bool) {
        titleSlide.move(to: visible ? 1 : 0, at: CACurrentMediaTime())
    }

    func sampleReveals(at time: TimeInterval) {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let width = tabsScroll.superview == nil ? 0 : 240 * (reduce ? leftSlide.target : leftSlide.value(at: time))
        let progress = reduce ? toolbarSlide.target : toolbarSlide.value(at: time)
        let title = titleHeight * (reduce ? titleSlide.target : titleSlide.value(at: time))
        if canvas.panelWidth != width || canvas.toolbarProgress != progress || canvas.titleOffset != title {
            visualEpoch &+= 1
            canvas.titleOffset = title
            canvas.toolbarProgress = progress
            canvas.panelWidth = width
        }
        // AppKit may reposition a subview during resize even when the animation
        // values are already settled. Compare against the actual view geometry.
        let titleOrigin = NSPoint(x: 0, y: title - titleHeight)
        if slidingTitle.frame.origin != titleOrigin { slidingTitle.setFrameOrigin(titleOrigin) }
        if slidingTitle.isHidden != (title == 0) { slidingTitle.isHidden = title == 0 }
        let panelOrigin = NSPoint(x: width - 240, y: 0)
        if tabsScroll.superview != nil && tabsScroll.frame.origin != panelOrigin { tabsScroll.setFrameOrigin(panelOrigin) }
        if width == 0 && leftSlide.target == 0 && tabsScroll.superview != nil { tabsScroll.removeFromSuperview() }
    }

    @objc private func displayDidRefresh(_ link: CADisplayLink) {
        hoverTick()
        sampleReveals(at: CACurrentMediaTime())
        guard hover?.testing != true else { return }
        let mouse = NSEvent.mouseLocation
        let local = canvas.convert(window.convertPoint(fromScreen: mouse), from: nil)
        canvas.updateTopClose(at: viewerHit && window.frame.contains(mouse) ? local : nil)
        canvas.updateMiddlePointer(at: local, overViewer: viewerHit && window.frame.contains(mouse) && window.isVisible && !window.isMiniaturized,
                                   pressed: CGEventSource.buttonState(.hidSystemState, button: .center))
    }

    func hoverTick() {
        guard active, let hover, window.isVisible, !window.isMiniaturized else { return }
        let mouse = NSEvent.mouseLocation
        guard window.frame.contains(mouse) else {
            if NSEvent.pressedMouseButtons == 0 { setViewerTitleBarVisible(false) }
            hover.tick(nil, editing: canvas.addressEditing)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastHitCheck > 0.04 {
            lastHitCheck = now
            viewerHit = NSWindow.windowNumber(at: mouse, belowWindowWithWindowNumber: 0) == window.windowNumber
        }
        if NSEvent.pressedMouseButtons == 0 {
            let distance = window.frame.maxY - mouse.y
            let threshold: CGFloat = titleSlide.target > 0 ? titleHeight + 110 : 52
            // Adding the title bar can temporarily change which AppKit window wins hit testing.
            // Once revealed, use the outer window geometry until the pointer leaves the bars.
            let overOpenList = canvas.panelWidth > 0 && mouse.x - window.frame.minX < canvas.panelWidth
            let nearTop = distance <= (overOpenList ? 3 : threshold) && (viewerHit || titleSlide.target > 0)
            setViewerTitleBarVisible(nearTop)
            let local = canvas.convert(window.convertPoint(fromScreen: mouse), from: nil)
            let point: CGPoint?
            if nearTop {
                // The title bar is outside the capture. Map it to Safari's top edge.
                let x = min(max(local.x, canvas.imageRect.minX), canvas.imageRect.maxX - 1)
                point = canvas.imageRect.contains(local) ? canvas.mapped(local) :
                    canvas.mapped(CGPoint(x: x, y: canvas.imageRect.minY + 1))

            } else {
                point = viewerHit && canvas.imageRect.contains(local) ? canvas.mapped(local) : nil
            }
            canvas.updateHoverCursor(at: overOpenList ? nil : point)
            let hoverPoint = viewerHit && canvas.bounds.contains(local) ? CGPoint(x: hover.bounds.minX + local.x, y: hover.bounds.midY) : point
            hover.tick(hoverPoint, nearTop: nearTop, editing: canvas.addressEditing)
            if canvas.panelWidth > 0 {
                let inside = viewerHit && tabsScroll.frame.contains(local)
                expandedTabs.trackPointer(inside ? local : nil, in: canvas)
            }
        }
    }
    private func captureConfiguration(_ bounds: CGRect) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        if #available(macOS 15, *) { configuration.showMouseClicks = false }
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.width = Int(bounds.width * 2); configuration.height = Int(bounds.height * 2)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        configuration.queueDepth = 3; configuration.showsCursor = false
        return configuration
    }
    @objc private func displaySleeping() {
        visualEpoch &+= 1
        displaysAsleep = true
        promotion?.cancel()
        wakeTask?.cancel()
        wakeTask = nil
    }
    @objc private func displayAwake() {
        displaysAsleep = false
        guard active, !closing else { return }
        wakeTask?.cancel()
        wakeTask = Task { @MainActor in
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled, active, !closing, let display else { return }
                let bounds = CGDisplayBounds(display.displayID)
                guard !busy, resizeTask == nil, CGDisplayIsActive(display.displayID) != 0,
                      !bounds.isEmpty else { continue }
                do { try startDisplayCapture(bounds) } catch { continue }
                detachStream()
                receivedFrame = false
                for _ in 0..<12 {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    guard !Task.isCancelled, active, !closing else { return }
                    if receivedFrame { break }
                }
                guard receivedFrame else { continue }
                canvas.displayBounds = bounds
                hover?.bounds = bounds
                canvas.refreshInputWindow()
                refreshToolbarCrop()
                scheduleViewportResize()
                wakeTask = nil
                promoteCaptureIfNeeded()
                diagnostic("capture reattached after interruption")
                return
            }
            wakeTask = nil
            lastFailure = "Display capture could not resume. Pin Safari again."
            stop()
        }
    }
    private func promoteCaptureIfNeeded() {
        guard active, !displaysAsleep, !closing, !busy, resizeTask == nil, wakeTask == nil,
              displayCapture != nil, stream == nil, promotion == nil,
              CACurrentMediaTime() >= retryCaptureAfter, let display else { return }
        retryCaptureAfter = CACurrentMediaTime() + 5
        promotion = Task { @MainActor in
            defer { promotion = nil }
            var candidate: SCStream?
            defer { candidate?.stopCapture { _ in } }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard !Task.isCancelled, self.display === display,
                      let screen = content.displays.first(where: { $0.displayID == display.displayID }) else { return }
                let bounds = canvas.displayBounds
                let output = Frames(queue: frameQueue, metal: canvas.metal)
                output.view = canvas
                var ready = false
                output.onFrame = { ready = true }
                let next = SCStream(filter: SCContentFilter(display: screen, excludingWindows: []),
                                    configuration: captureConfiguration(bounds), delegate: self)
                candidate = next
                try next.addStreamOutput(output, type: .screen, sampleHandlerQueue: frameQueue)
                try await next.startCapture()
                for _ in 0..<30 {
                    if ready { break }
                    try await Task.sleep(nanoseconds: 40_000_000)
                }
                try Task.checkCancellation()
                guard ready, active, !displaysAsleep, self.display === display,
                      bounds == canvas.displayBounds, resizeTask == nil, stream == nil else { return }
                stream = next
                promotedFrames = output
                candidate = nil
                displayCapture?.stop()
                displayCapture = nil
                refreshToolbarCrop()
                diagnostic("primary capture restored after first delivered frame")
            } catch { if !Task.isCancelled { diagnostic("primary capture unavailable; retaining fallback") } }
        }
    }
    private func detachStream() {
        toolbarFilterTask?.cancel()
        excludedToolbarID = nil
        promotion?.cancel(); promotedFrames = nil
        let previous = stream
        stream = nil
        previous?.stopCapture { _ in }
    }
    private func startDisplayCapture(_ bounds: CGRect) throws {
        guard let display, let capture = SidebarDisplayCapture(display: display.displayID,
            width: Int(bounds.width * 2), height: Int(bounds.height * 2), queue: frameQueue,
            frame: { [frames] pixel in if let pixel { frames.present(pixel) } }) else {
            throw Failure.message("macOS could not start display capture.")
        }
        displayCapture?.stop()
        displayCapture = capture
        diagnostic("video-only display capture started")
    }
    func maintainPinnedGeometry(_ id: CGWindowID, on display: SidebarVirtualDisplay) -> Bool {
        let undersized = RestorePinnedSpace(id, display.displayID)
        if undersized && !busy && resizeTask == nil && !window.inLiveResize {
            undersizedSamples += 1
            if undersizedSamples == 2, let target = safariWindow {
                let bounds = CGDisplayBounds(display.displayID)
                // Repair only the pinned window, after the display mode has settled.
                if (axValue(target, "AXFullScreen") as? Bool) == false {
                    _ = AXUIElementSetAttributeValue(target, "AXFullScreen" as CFString, kCFBooleanTrue)
                } else {
                    try? axSet(target, "AXSize", sizeValue(bounds.size))
                    try? axSet(target, "AXPosition", positionValue(bounds.origin))
                }
                diagnostic("repairing undersized pinned Safari window on virtual display")
            } else if undersizedSamples >= 8 {
                lastFailure = "Safari stopped filling the temporary display. Your Safari window has been restored."
                return false
            }
        } else {
            undersizedSamples = 0
        }
        return true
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
    // A toolbar reveal can move Safari's chrome and temporarily change the canvas
    // constraints. Neither changes the user's chosen window size.
    private var calibratedPageInset: CGFloat?
    private var chromeAllowance: CGFloat = 0
    private var captureSize: CGSize {
        CGSize(width: window.frame.width, height: window.frame.height + chromeAllowance)
    }
    private func saveViewerFrame() {
        if windowReady, active, !busy, !closing, !window.inLiveResize {
            UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: "PinnedViewerFrame")
        }
    }
    func windowDidBecomeKey(_ notification: Notification) {
        guard active, let target = safariWindow else { return }
        AXUIElementPerformAction(target, kAXRaiseAction as CFString)
    }
    func windowDidMove(_ notification: Notification) { saveViewerFrame() }
    func windowDidEndLiveResize(_ notification: Notification) { saveViewerFrame(); scheduleViewportResize() }
    func windowDidResize(_ notification: Notification) { visualEpoch &+= 1; saveViewerFrame(); scheduleViewportResize() }
    private func applyViewport(_ size: CGSize) async throws {
        let bounds = try await resizeDisplay(to: size)
        if rejectNextTestResize {
            rejectNextTestResize = false
            throw Failure.message("Simulated capture reconfiguration failure.")
        }
        if let stream { try await stream.updateConfiguration(captureConfiguration(bounds)) }
        else { try startDisplayCapture(bounds) }
        try Task.checkCancellation()
        canvas.displayBounds = bounds
        hover?.bounds = bounds
        calibratedPageInset = nil
        refreshToolbarCrop()
    }
    private func scheduleViewportResize() {
        guard active, !busy, !window.inLiveResize, resizeTask == nil, viewportSize(captureSize) != canvas.displayBounds.size else { return }
        resizeTask = Task { @MainActor [self] in
            defer { resizeTask = nil }
            do {
                try await Task.sleep(nanoseconds: 50_000_000)
                let requested = viewportSize(captureSize)
                guard active, !window.inLiveResize, requested != canvas.displayBounds.size else { return }
                let previous = canvas.displayBounds
                let previousInset = calibratedPageInset
                do {
                    try await applyViewport(requested)
                } catch {
                    try Task.checkCancellation()
                    guard let display, active, !closing,
                          CGDisplayBounds(display.displayID).origin == previous.origin,
                          originalDisplays.allSatisfy({ activeDisplays()[$0.key] == $0.value }) else { throw error }
                    try await applyViewport(previous.size)
                    if let previousInset {
                        calibratedPageInset = previousInset
                        canvas.pageInset = previousInset
                        canvas.updateCrop()
                    }
                    let top = NSPoint(x: window.frame.minX, y: window.frame.maxY)
                    window.setContentSize(NSSize(width: previous.width, height: previous.height - chromeAllowance))
                    window.setFrameTopLeftPoint(top)
                    saveViewerFrame()
                    diagnostic("resize recovered at previous viewport")
                }
                // If the user kept resizing while macOS applied the mode, pick up the latest dimensions.
                DispatchQueue.main.async { [weak self] in self?.scheduleViewportResize() }
            } catch is CancellationError {
            } catch {
                diagnostic("resize error: \(error.localizedDescription)")
                lastFailure = error.localizedDescription
                resizeTask = nil
                stop()
            }
        }
    }
    private func discardChild() {
        guard let owner else { return }
        window.orderOut(nil)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        owner.additional = owner.additional.filter { $0.value !== self }
    }
    @objc func stop() {
        guard !busy else { return }
        busy = true
        enableItem.isEnabled = false
        startTask = Task { @MainActor in
            await restore()
            if lastFailure == nil { showingSetup = false }
            status.stringValue = lastFailure ?? "Safari restored. The temporary display has been removed."
            busy = false
            updatePermissionControls()
            discardChild()
        }
    }
    func restore() async {
        if active { UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: "PinnedViewerFrame") }
        visualTask?.cancel(); visualEpoch &+= 1; lastIcons = []; lastLeftLabels = []; lastTopLabels = []
        active = false
        canvas.updateTopClose(at: nil)
        resizeTask?.cancel(); resizeTask = nil
        pointerDisplayLink?.invalidate(); pointerDisplayLink = nil
        // Safari's tab layout and toolbar preference are shared by every window.
        let sibling = (owner ?? self).sessions.first { $0 !== self && $0.active }
        if let sibling, let hover {
            if sibling.hover != nil { sibling.hover?.savedLayout = hover.savedLayout ?? sibling.hover?.savedLayout }
            hover.savedLayout = nil
            sibling.savedToolbar = savedToolbar ?? sibling.savedToolbar
            savedToolbar = nil
        }
        hover?.stop(); hover = nil
        reopenRefresh?.cancel(); reopenRefresh = nil
        heartbeat?.invalidate(); heartbeat = nil
        undersizedSamples = 0
        canvas.releaseButtons(); canvas.inputEnabled = false
        displayCapture?.stop(); displayCapture = nil
        frames.onFrame = nil
        wakeTask?.cancel(); wakeTask = nil
        detachStream()
        if let target = safariWindow {
            if let savedToolbar { setToolbarVisible(savedToolbar) }
            savedToolbar = nil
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
        expandedTabs.removeFromSuperview(); tabsScroll.documentView = nil
        cachedTabs = nil; cachedToolbarMenu = nil
        safariWindow = nil; safariApp = nil
        display = nil; originalDisplays = [:]; active = false; stopButton.isEnabled = false; canvas.captureLayer.contents = nil
        window.contentResizeIncrements = NSSize(width: 1, height: 1)
        canvas.addressEditing = false; canvas.ignoreAddressFocus = false
        calibratedPageInset = nil
        chromeAllowance = 0
        canvas.pageInset = nil; canvas.chromeBottom = 0; canvas.menuHeight = 0; canvas.showsToolbar = false; canvas.updateCrop()
        leftSlide = RevealSlide(); toolbarSlide = RevealSlide(); titleSlide = RevealSlide()
        sampleReveals(at: CACurrentMediaTime())
        canvasBottom.constant = 0
        let hostFrame = window.frame
        window.styleMask = [.nonactivatingPanel, .titled, .closable, .miniaturizable, .resizable]
        updateWindowCorners()
        window.contentMinSize = NSSize(width: 640, height: 440)
        window.setFrame(hostFrame, display: true)
        canvas.isHidden = true
        controls.isHidden = false
        if lastFailure == nil && !busy { showingSetup = false }
        updatePermissionControls()
    }
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        let source = ObjectIdentifier(stream)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.active, self.stream.map(ObjectIdentifier.init) == source, !self.displaysAsleep else { return }
            diagnostic("capture interrupted: \(error.localizedDescription)")
            self.displayAwake()
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        continueAfterPermissions = false
        sender.orderOut(nil)
        if active { (owner ?? self).skippedID = canvas.targetWindowID }
        if busy { startTask?.cancel() } else if active { stop() }
        return false
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationReady { return .terminateNow }
        guard !closing else { return .terminateCancel }
        closing = true
        permissionTimer?.invalidate(); permissionTimer = nil
        startTask?.cancel()
        Task { @MainActor in
            for child in Array(additional.values) {
                child.closing = true
                child.startTask?.cancel()
                await child.startTask?.value
                await child.restore()
                child.discardChild()
            }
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
