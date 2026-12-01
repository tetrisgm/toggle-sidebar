import Cocoa
import ScreenCaptureKit

// A failed developer check should exit with an error, not open a macOS crash dialog.
func require(_ condition: @autoclosure () -> Bool, _ message: String = "check failed") {
    guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
}

if CommandLine.arguments.contains("--self-test-visual-chrome") {
    let sample = NSImage(size: NSSize(width: 500, height: 160))
    sample.lockFocus()
    NSColor.white.setFill()
    NSBezierPath(rect: NSRect(origin: .zero, size: sample.size)).fill()
    for (i, name) in ["Mountain", "Notebook"].enumerated() {
        (name as NSString).draw(at: CGPoint(x: 18 + 240*i, y: 90), withAttributes: [.font: NSFont.systemFont(ofSize: 24), .foregroundColor: NSColor.black])
    }
    sample.unlockFocus()
    let image = sample.cgImage(forProposedRect: nil, context: nil, hints: nil)!
    let region = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    let observed = try VisualChrome.words(image, region: region)
    require(observed.count == 2, "OCR must read both landmarks")
    require(!VisualChrome.displaced(observed, observed: observed, hidden: false, horizontal: true), "identical screenshot")
    let shifted = observed.map { ChromeAnchor(text: $0.text, center: CGPoint(x: $0.center.x, y: $0.center.y + 30)) }
    require(VisualChrome.displaced(shifted, observed: observed, hidden: false, horizontal: true), "shifted toolbar")
    require(VisualChrome.displaced(observed, observed: observed, hidden: true, horizontal: true), "unexpected visible toolbar")
    require(!VisualChrome.displaced(observed, observed: Array(observed.prefix(1)), hidden: true, horizontal: true), "single page title")
    print("PASS rendered OCR landmarks: aligned, shifted, unexpectedly visible and ambiguous")
} else if CommandLine.arguments.contains("--self-test-title-zoom") {
    MainActor.assumeIsolated {
        _ = NSApplication.shared
        let panel = ViewerWindow(contentRect: NSRect(x: 180, y: 180, width: 800, height: 600),
                                 styleMask: [.nonactivatingPanel, .closable, .miniaturizable, .resizable],
                                 backing: .buffered, defer: false)
        let bar = SlidingTitleBar(frame: NSRect(x: 0, y: 0, width: 800, height: 28))
        panel.contentView!.addSubview(bar)
        let label = NSTextField(labelWithString: "Minimalism for Safari")
        label.frame = NSRect(x: 80, y: 3, width: 640, height: 22)
        bar.addSubview(label)
        let button = NSButton(frame: NSRect(x: 8, y: 6, width: 16, height: 16))
        bar.addSubview(button)
        require(bar.hitTest(NSPoint(x: 15, y: 14)) === button, "window control intercepted")
        let initial = panel.frame
        let area = panel.screen!.visibleFrame
        for x in [400, 750] {
            let point = NSPoint(x: x, y: 14)
            let hit = bar.hitTest(point)
            require(hit === bar, "double-click missed title bar")
            let event = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 2, pressure: 1)!
            hit?.mouseDown(with: event)
            require(panel.frame == (x == 400 ? area : initial), "unexpected zoom frame: \(panel.frame)")
        }
        print("PASS: title double-click fills the available screen and restores the original frame")
    }
} else if CommandLine.arguments.contains("--self-test-onboarding") {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = App()
        app.setActivationPolicy(.regular)
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        require(delegate.startButton.title == "Get Started" && !delegate.startButton.isHidden && delegate.permissionRows.isHidden && delegate.dragHelp.isHidden, "welcome should introduce the product before permissions")
        let content = delegate.window.contentView!
        content.layoutSubtreeIfNeeded()
        let hero = delegate.controls.arrangedSubviews[0]
        require(!hero.isHidden && hero.frame.width >= 480 && hero.frame.width <= 720
                && abs(hero.frame.width / hero.frame.height - 2.24) < 0.01, "welcome demo size: \(hero.frame)")
        require(content.bounds.contains(delegate.controls.frame), "welcome overflows the window: \(delegate.controls.frame)")
        require(delegate.startButton.frame.height >= 30 && !delegate.startButton.frame.intersects(hero.frame),
                "Get Started must be full height and clear of the demo")
        let welcomeFrame = delegate.window.frame
        // Run from a staged bundle so Get Started cannot move a real Safari window.
        delegate.startButton.performClick(nil)
        content.layoutSubtreeIfNeeded()
        require(hero.isHidden && delegate.window.frame == welcomeFrame && content.bounds.contains(delegate.controls.frame),
                "setup should replace the demo in place without resizing the window")
        require(delegate.screenPermission.isHidden == (delegate.screenAccessConfirmed || CGPreflightScreenCaptureAccess()), "screen permission state mismatch")
        require(delegate.accessibilityPermission.isHidden == AXIsProcessTrusted(), "accessibility state mismatch")
        let ready = delegate.installed && delegate.screenPermission.isHidden && delegate.accessibilityPermission.isHidden
        require(delegate.startButton.isEnabled == ready && delegate.startButton.isHidden == !ready, "start action should require permissions and installation")
        require(delegate.canvas.isHidden && delegate.window.frame.width >= 640 && delegate.window.frame.height >= 480, "setup should open without the browsing canvas")
        if ready {
            require(delegate.controls.arrangedSubviews.filter { !$0.isHidden }.contains(delegate.startButton), "ready window should show the pin button")
        }
        require((delegate.dragHelp as? NSStackView)?.arrangedSubviews.first is AppIconDragView, "draggable bundle icon missing")
        delegate.window.styleMask = [.resizable, .closable, .miniaturizable]
        delegate.window.contentView?.layoutSubtreeIfNeeded()
        let frame = delegate.window.frame
        let viewport = delegate.canvas.bounds.size
        for visible in [true, false] {
            delegate.setViewerTitleBarVisible(visible)
            delegate.sampleReveals(at: CACurrentMediaTime() + 1)
            require((delegate.canvas.titleOffset > 0) == visible, "title bar visibility")
            require(delegate.window.frame == frame && delegate.canvas.bounds.size == viewport, "revealing the title bar resized the viewport")
        }
        print("PASS: native title bar reveals and hides at a fixed window and viewport size")
        delegate.permissionTimer?.invalidate()
        delegate.window.orderOut(nil)
        print("PASS: setup sections, permission visibility, install gate and draggable app icon")
    }
} else if CommandLine.arguments.contains("--self-test-address") {
    MainActor.assumeIsolated {
        let canvas = SafariView(frame: CGRect(x: 0, y: 0, width: 1200, height: 800))
        canvas.displayBounds = CGRect(x: 2560, y: 0, width: 1200, height: 914)
        canvas.menuHeight = 30
        canvas.chromeBottom = 114
        let element = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        let hover = SafariHover(window: element, app: element, bounds: CGRect(x: 0, y: 0, width: 1200, height: 800))
        hover.onToolbar = { canvas.showsToolbar = $0; canvas.toolbarProgress = $0 ? 1 : 0 }
        func key(_ code: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags = []) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: 0, context: nil, characters: chars,
                charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
            canvas.updateAddressEditing(for: event)
        }
        for dismissal: UInt16 in [53, 36] {
            key(37, "l", .command)
            for depth in [180, 300, 550] {
                hover.tick(CGPoint(x: 600, y: depth), nearTop: canvas.addressEditing)
                require(canvas.sourceRect.contains(CGPoint(x: 3160, y: 54)) && canvas.sourceRect.contains(CGPoint(x: 2780, y: 98)), "address editing lost toolbar at depth "+String(depth))
            }
            key(dismissal, "")
            hover.tick(CGPoint(x: 600, y: 550), nearTop: canvas.addressEditing)
            require(canvas.sourceRect.minY == canvas.displayBounds.minY + canvas.chromeBottom, "dismissed address field kept toolbar visible")
        }
        print("PASS: Command-L holds the toolbar through deep pointer movement until Escape or Return")
    }
} else if CommandLine.arguments.contains("--self-test-hover") {
    var intent = HoverIntent()
    var failed = false
    func check(_ pass: Bool, _ label: String) { if !pass { fputs("FAIL: \(label)\n", stderr); failed = true } }
    check(!intent.settled(CGPoint(x: 20, y: 100), at: 0, delay: 0.04, slop: 8), "entry waits")
    check(!intent.settled(CGPoint(x: 60, y: 100), at: 0.05, delay: 0.04, slop: 8), "fast crossing resets dwell")
    check(intent.settled(CGPoint(x: 62, y: 102), at: 0.10, delay: 0.04, slop: 8), "settled jitter reveals")
    intent.reset()
    check(!intent.settled(CGPoint(x: 62, y: 102), at: 1, delay: 0.04, slop: 8), "leaving resets dwell")
    var scrub = TabScrub()
    check(!scrub.moved(to: 50, row: 1), "opening over first row selects it")
    check(!scrub.moved(to: 50, row: 2), "stationary layout change selects a row")
    check(!scrub.moved(to: 52, row: 1), "pointer jitter selects first tab")
    check(scrub.moved(to: 78, row: 2), "vertical movement failed to select next tab")
    check(!scrub.moved(to: 84, row: 2), "same row selected twice")
    check(scrub.moved(to: 50, row: 1), "intentional return failed to select first tab")
    if failed { exit(1) }
    print("PASS: reveal preserves selection and deliberate row changes scrub once")
    print("PASS: viewer hover intent: entry, fast pass, settled jitter and leave")
} else if CommandLine.arguments.contains("--self-test-display") {
    setbuf(stdout, nil)
    let before = Set(NSScreen.screens.map { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! NSNumber).uint32Value })
    autoreleasepool {
        let display = SidebarVirtualDisplay(width: 1440, height: 900)
        require(display != nil, "virtual display creation failed")
        require(CGDisplayIsOnline(display!.displayID) != 0, "virtual display is offline")
        print("PASS: temporary display online, 1440×900")
        let id = display!.displayID
        require(display!.resize(toWidth: 1000, height: 700), "mode resize failed")
        for _ in 0..<60 {
            if CGDisplayBounds(display!.displayID).size == CGSize(width: 1000, height: 700), CGDisplayIsActive(id) != 0 { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.033))
        }
        require(display!.displayID == id, "mode resize changed display identity")
        require(CGDisplayBounds(id).size == CGSize(width: 1000, height: 700), "logical viewport did not resize")
        print("PASS: same active display resizes to 1000×700 logical points")
        let virtualScreen = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id }
        print("Reported backing scale:", virtualScreen?.backingScaleFactor ?? 0)

    }
    Thread.sleep(forTimeInterval: 1)
    var ids = [CGDirectDisplayID](repeating: 0, count: 32); var count: UInt32 = 0
    CGGetActiveDisplayList(32, &ids, &count)
    require(Set(ids.prefix(Int(count))) == before, "display cleanup failed")
    print("PASS: original display set restored")
} else if CommandLine.arguments.contains("--self-test-slide-tabs") {
    MainActor.assumeIsolated {
        guard let argument = CommandLine.arguments.last, let id = UInt32(argument) else { exit(1) }
        let canvas = SafariView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        canvas.displayBounds = canvas.bounds
        let list = TabPreview()
        let document = NSView(frame: canvas.bounds)
        list.show(in: document, windowID: id, expanded: true)
        document.layoutSubtreeIfNeeded()
        let rows = list.arrangedSubviews.compactMap { $0 as? NSButton }.filter { $0.tag > 0 }
        require((list.arrangedSubviews.last as? NSButton)?.title == "New Tab", "missing final New Tab button")
        require(!rows.isEmpty && rows.allSatisfy { $0.frame.width == 230 && !$0.title.isEmpty }, "missing Safari tab rows")
        print("PASS: displayed titles for", rows.count, "live Safari tabs in an offscreen tab list")
    }
} else if CommandLine.arguments.contains("--self-test-mapping") {
    MainActor.assumeIsolated {
        let view = SafariView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        view.displayBounds = CGRect(x: 3000, y: 0, width: 1440, height: 900)
        let rect = view.imageRect
        require(rect == CGRect(x: 0, y: 25, width: 1200, height: 750))
        require(view.mapped(rect.origin) == CGPoint(x: 3000, y: 0))
        require(view.mapped(CGPoint(x: 600, y: 400)) == CGPoint(x: 3720, y: 450))
        require(view.mapped(CGPoint(x: rect.maxX, y: rect.maxY)) == CGPoint(x: 4440, y: 900))
        view.displayBounds = CGRect(x: 2560, y: 0, width: 1200, height: 882)
        view.chromeBottom = 82
        view.menuHeight = 30
        for visible in [false, true, false, true] {
            view.showsToolbar = visible
            view.toolbarProgress = visible ? 1 : 0
            let top: CGFloat = visible ? 30 : 82
            require(view.imageRect == view.bounds)
            require(view.mapped(.zero) == CGPoint(x: 2560, y: top))
            require(view.mapped(CGPoint(x: 1200, y: 800)) == CGPoint(x: 3760, y: top + 800))
        }
        view.displayBounds.size.height += 36
        view.updateCrop()
        require(view.imageRect.width < view.bounds.width && view.imageRect.minX == 0, "letterboxed tab column must touch the left edge")
        require(view.captureLayer.frame == view.imageRect, "render and input frames differ")
        require(view.mapped(CGPoint(x: 0, y: 400)).x == view.displayBounds.minX, "left edge missed Safari")
        let before = view.imageRect, middle = CGPoint(x: 600, y: 400)
        let source = view.mapped(middle)
        for offset: CGFloat in [240, 0, 240, 0] {
            view.panelWidth = offset
            require(view.imageRect == before.offsetBy(dx: offset, dy: 0), "panel resized the page")
            require(view.mapped(CGPoint(x: middle.x + offset, y: middle.y)) == source, "panel displaced click target")
        }
        print("PASS: opening and closing tab list translates capture and clicks without scaling")
        var slide = RevealSlide()
        slide.move(to: 1, at: 1)
        let half = slide.value(at: 1.09)
        require(abs(half - 0.5) < 0.001)
        slide.move(to: 0, at: 1.09)
        require(slide.value(at: 1.09) == half && slide.value(at: 2) == 0)
        view.panelWidth = 240 * half
        view.titleOffset = 28 * half
        view.toolbarProgress = half
        view.updateCrop()
        require(abs(view.captureLayer.frame.minX - view.imageRect.minX) < 0.001 && abs(view.captureLayer.frame.minY - view.imageRect.minY) < 0.001 && view.mapped(view.imageRect.origin) == view.sourceRect.origin, "mid-slide mapping")
        require(abs(view.sourceRect.minY - 56) < 0.001)
        print("PASS: midpoint crop and input geometry agree, reversal is continuous")
        view.targetPID = 42
        view.targetWindowID = 10
        func window(_ id: Int, _ pid: Int, _ frame: CGRect) -> [String: Any] {
            [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid,
             kCGWindowBounds as String: frame.dictionaryRepresentation]
        }
        let suggestion = CGRect(x: 2850, y: 90, width: 480, height: 360)
        let point = CGPoint(x: 2900, y: 170)
        let popup = window(11, 42, suggestion)
        let browser = window(10, 42, view.displayBounds)
        let hit = view.overlay(at: point, windows: [window(12, 43, suggestion), popup, browser])
        require(hit?.id == 11 && hit?.bounds.origin == suggestion.origin, "suggestion popup routing")
        require(view.overlay(at: point, windows: [browser, popup]) == nil, "obscured popup intercepted page")
        require(view.overlay(at: point, windows: [browser]) == nil, "new tab did not use its page window")
        print("PASS: suggestion panel and page clicks resolve to their respective windows")
        print("PASS: letterboxing, display offset, corners and centre map correctly")
    }
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = App()
        app.setActivationPolicy(.regular); app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
