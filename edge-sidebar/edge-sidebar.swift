// edge-sidebar: shows an app's sidebar while the pointer rests on the left side of its window and hides it again when
// the pointer leaves. It only watches the pointer and window frames (no special permission); the keyboard shortcut is
// sent by BetterTouchTool through named triggers (btt://trigger_named). Config: ~/.config/edge-sidebar.json maps
// bundle identifier -> named trigger (one toggle used for both directions), or -> {"show": trigger, "hide": trigger,
// "activate": false (the trigger does not need the app in front), "collapseNew": true (run "hide" for windows that appear),
// "zone": px (hover area for this app instead of the default)}. Run by LaunchAgent local.edge-sidebar (install.sh).
import Cocoa

let zone: CGFloat = 28       // px inside the window's left edge that count as "there"
let skipTop: CGFloat = 52    // title bar / traffic lights are left alone
let keep: CGFloat = 340      // revealed sidebar stays while the pointer is within this many px of the left edge
let dwell = 0.06, grace = 0.3
let scrubWidth: CGFloat = 160 // only the left part of a tab row selects it; moving right keeps the current tab

let configURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/edge-sidebar.json")
struct Rule { let show: String; let hide: String; let activate: Bool; let collapseNew: Bool; let zone: CGFloat; var scrub: Bool = false; var hoverDelay: Double = dwell; var hideDelay: Double = grace; var hoverSlop: CGFloat = 0 }
var table: [String: Rule] = [:], tableDate = Date.distantPast
func loadTable() {
  guard let d = (try? FileManager.default.attributesOfItem(atPath: configURL.path))?[.modificationDate] as? Date, d != tableDate,
        let data = try? Data(contentsOf: configURL), let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
  table = [:]; tableDate = d
  for (k, v) in j {
    if let s = v as? String { table[k] = Rule(show: s, hide: s, activate: true, collapseNew: false, zone: zone) }
    else if let o = v as? [String: Any], let sh = o["show"] as? String, let hi = o["hide"] as? String {
      table[k] = Rule(show: sh, hide: hi, activate: o["activate"] as? Bool ?? true, collapseNew: o["collapseNew"] as? Bool ?? false, zone: CGFloat(o["zone"] as? Double ?? Double(zone)), scrub: o["scrubTabs"] as? Bool ?? false, hoverDelay: max(0, o["hoverDelay"] as? Double ?? dwell), hideDelay: max(0, o["hideDelay"] as? Double ?? grace), hoverSlop: CGFloat(max(0, o["hoverSlop"] as? Double ?? 0)))
    }
  }
}

struct Hit { let id: Int; let pid: pid_t; let bundle: String; let rect: CGRect }
let minSize = CGSize(width: 500, height: 300)   // smaller windows (popovers, previews, panels) are ignored
func windowAt(_ p: CGPoint) -> Hit? {
  guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
  var small: Hit? = nil
  for w in list {
    guard (w[kCGWindowLayer as String] as? Int) == 0, (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
          let b = w[kCGWindowBounds as String] as? [String: CGFloat], let x = b["X"], let y = b["Y"], let wd = b["Width"], let h = b["Height"] else { continue }
    let r = CGRect(x: x, y: y, width: wd, height: h)
    guard r.contains(p) else { continue }
    let pid = pid_t(w[kCGWindowOwnerPID as String] as? Int ?? 0)
    let hit = Hit(id: w[kCGWindowNumber as String] as? Int ?? 0, pid: pid, bundle: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "", rect: r)
    // An app's own small windows (tab previews, tooltips, popovers) are looked through to its main window below;
    // a small window of another app on top counts as that app.
    if r.width < minSize.width || r.height < minSize.height { if small == nil { small = hit }; continue }
    if let sm = small, sm.pid != pid { return sm }
    return hit
  }
  return small
}
// The Dock and menu bar are outside every screen's visible frame; the pointer there never counts.
func inVisibleArea(_ p: CGPoint) -> Bool {
  guard let primary = NSScreen.screens.first else { return false }
  let c = CGPoint(x: p.x, y: primary.frame.height - p.y)
  return NSScreen.screens.contains { $0.visibleFrame.contains(c) }
}
func send(_ trigger: String, to pid: pid_t, activate: Bool = true) {
  guard let app = NSRunningApplication(processIdentifier: pid) else { return }
  let front = NSWorkspace.shared.frontmostApplication
  let fire = {
    let c = NSWorkspace.OpenConfiguration(); c.activates = false
    NSWorkspace.shared.open(URL(string: "btt://trigger_named/?trigger_name=" + trigger)!, configuration: c, completionHandler: nil)
  }
  if !activate || front?.processIdentifier == pid { fire(); return }
  app.activate()
  DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
    fire()
    // Hiding after the pointer moved on to another app: give that app the focus back.
    if let f = front, let now = windowAt(CGEvent(source: nil)?.location ?? .zero), now.pid == f.processIdentifier {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { f.activate() }
    }
  }
}

// Events go to stderr (~/Library/Logs/edge-sidebar.log): what fired, and why a pointer near a left edge was ignored.
var lastNote = ""
func note(_ m: String) {
  if m == lastNote { return }; lastNote = m
  let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
  FileHandle.standardError.write((f.string(from: Date()) + " " + m + "\n").data(using: .utf8)!)
}
let tracePath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/edge-sidebar.trace").path
// Safari tab scrubbing ("scrubTabs": true): while the tab column is revealed, the tab under the pointer is shown
// as the pointer passes over it, and the last one shown stays selected. Row positions come from BetterTouchTool's "safari_tab_geometry" trigger (Accessibility), the
// switching itself sends a direct Apple Event to Safari (needs the one-time "control Safari" approval).
let geometryPath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/safari-tab-geometry").path
struct Scrub { var rows: [CGRect] = []; var rowsAt = Date(); var geometryDate = Date.distantPast; var shown: Int? = nil }
var scrub: Scrub? = nil
let safariQueue = DispatchQueue(label: "safari")
var pendingTab: Int? = nil
// Codes from Safari.sdef and the macOS Apple Event headers.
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
func selectSafariTab(_ index: Int) {
  do {
    let reply = try tabSelectionEvent(index).sendEvent(options: .waitForReply, timeout: 1)
    let code = reply.paramDescriptor(forKeyword: UInt32(keyErrorNumber))?.int32Value ?? 0
    if code != 0 { note("safari tab selection error: \(code)") }
  } catch { note("safari tab selection failed: \(error.localizedDescription)") }
}

func showTab(_ index: Int) {          // coalesced: only the newest request runs
  let first = pendingTab == nil; pendingTab = index
  guard first else { return }
  safariQueue.async {
    while true {
      var i: Int? = nil; DispatchQueue.main.sync { i = pendingTab }
      guard let idx = i else { return }
      selectSafariTab(idx)
      var done = false; DispatchQueue.main.sync { if pendingTab == idx { pendingTab = nil; done = true } }
      if done { return }
    }
  }
}
func loadRows() {
  guard let state = scrub,
        let date = (try? FileManager.default.attributesOfItem(atPath: geometryPath))?[.modificationDate] as? Date,
        date != state.geometryDate,
        let text = try? String(contentsOfFile: geometryPath, encoding: .utf8) else { return }
  scrub?.geometryDate = date
  scrub?.rows = text.split(separator: "\n").compactMap { l in
    let v = l.split(separator: " ").compactMap { Double($0) }; return v.count == 4 ? CGRect(x: v[0], y: v[1], width: v[2], height: v[3]) : nil }
}
func refreshRows() {
  scrub?.rowsAt = Date()
  let c = NSWorkspace.OpenConfiguration(); c.activates = false
  NSWorkspace.shared.open(URL(string: "btt://trigger_named/?trigger_name=safari_tab_geometry")!, configuration: c, completionHandler: nil)
}
func startScrub() {
  scrub = Scrub()
  try? FileManager.default.removeItem(atPath: geometryPath)
  // The expand action publishes fresh geometry as soon as the column is ready.
}
func scrubTick(_ p: CGPoint) {
  loadRows() // BTT writes asynchronously; URL completion does not mean geometry is ready.
  if let s = scrub, Date().timeIntervalSince(s.rowsAt) > 1.5 { refreshRows() }
  guard var s = scrub else { return }                   // the column may have scrolled
  let hits = s.rows.enumerated().filter {
    let row = $0.element
    return row.contains(p) && p.x < row.minX + min(row.width, scrubWidth)
  }
  guard hits.count == 1 else { return }                                           // off the rows, or ambiguous
  let idx = hits[0].offset + 1
  if s.shown != idx { s.shown = idx; scrub = s; note("scrub: select tab \(idx)"); showTab(idx) }
}
func endScrub() {
  guard let s = scrub else { return }
  scrub = nil
  if let t = s.shown { note("scrub: stayed on tab \(t)") }
}
var last = CGPoint(x: -1, y: -1)
// With hoverSlop enabled, dwell measures a pause near one point, rather than time spent crossing the zone.
func hoverMoved(from anchor: CGPoint, to point: CGPoint, slop: CGFloat) -> Bool {
  slop > 0 && hypot(point.x - anchor.x, point.y - anchor.y) > slop
}
var candidate: (id: Int, since: Date, anchor: CGPoint)? = nil
var revealed: (hit: Hit, rule: Rule, outSince: Date?)? = nil
loadTable()
Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { _ in
  guard let p = CGEvent(source: nil)?.location else { return }
  let moved = p != last; last = p
  if !moved && candidate == nil && revealed?.outSince == nil && scrub == nil { return }
  if CGEventSource.buttonState(.combinedSessionState, button: .left) { candidate = nil; return }   // not while dragging
  let hit = windowAt(p)
  // Trace mode: while ~/.config/edge-sidebar.trace exists, log what is under the pointer whenever it is near a left edge.
  if FileManager.default.fileExists(atPath: tracePath), p.x - (hit?.rect.minX ?? -9999) < 400 {
    lastNote = ""; note("trace x=\(Int(p.x)) y=\(Int(p.y)) over \(hit?.bundle ?? "nothing") \(Int(hit?.rect.width ?? 0))x\(Int(hit?.rect.height ?? 0)) left=\(Int(hit?.rect.minX ?? 0)) state=\(revealed != nil ? "revealed" : candidate != nil ? "candidate" : "idle")")
  }
  if var r = revealed {
    if let h = hit, h.id == r.hit.id { r.hit = h }
    let rect = r.hit.rect
    if hit?.pid == r.hit.pid && rect.contains(p) && p.x <= rect.minX + keep { r.outSince = nil; revealed = r; return }
    if r.outSince == nil { r.outSince = Date(); revealed = r; if r.rule.hideDelay > 0 { return } }
    if Date().timeIntervalSince(r.outSince!) >= r.rule.hideDelay { revealed = nil; if r.rule.scrub { endScrub() }; note("hide \(r.hit.bundle) pointer x=\(Int(p.x)) over \(hit?.bundle ?? "nothing")"); send(r.rule.hide, to: r.hit.pid, activate: r.rule.activate) }
    return
  }
  loadTable()
  guard let h = hit, let trigger = table[h.bundle] else { candidate = nil; return }
  guard p.x <= h.rect.minX + trigger.zone else { candidate = nil; return }
  guard h.rect.width >= minSize.width, h.rect.height >= minSize.height, inVisibleArea(p),
        p.y >= h.rect.minY + skipTop, p.y <= h.rect.maxY - 8 else {
    note("ignored \(h.bundle): window \(Int(h.rect.width))x\(Int(h.rect.height)) pointer x=\(Int(p.x)) y=\(Int(p.y)) visible=\(inVisibleArea(p))"); candidate = nil; return }
  if candidate?.id != h.id || hoverMoved(from: candidate!.anchor, to: p, slop: trigger.hoverSlop) {
    candidate = (h.id, Date(), p)
    if trigger.hoverDelay > 0 { return }
  }
  if Date().timeIntervalSince(candidate!.since) >= trigger.hoverDelay { candidate = nil; revealed = (h, trigger, nil); if trigger.scrub { startScrub() }; note("show \(h.bundle) pointer x=\(Int(p.x)) y=\(Int(p.y))"); send(trigger.show, to: h.pid, activate: trigger.activate) }
}
// Apps with "collapseNew": windows that appear (and the ones present at start) get the hide trigger once.
var seen = Set<Int>()
Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
  loadTable()
  guard table.values.contains(where: { $0.collapseNew }),
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return }
  var now = Set<Int>(), fire: [pid_t: Rule] = [:]
  for w in list where (w[kCGWindowLayer as String] as? Int) == 0 {
    let id = w[kCGWindowNumber as String] as? Int ?? 0, pid = pid_t(w[kCGWindowOwnerPID as String] as? Int ?? 0)
    guard let b = w[kCGWindowBounds as String] as? [String: CGFloat], (b["Width"] ?? 0) >= minSize.width, (b["Height"] ?? 0) >= minSize.height else { continue }
    now.insert(id)
    if !seen.contains(id), let b = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier, let r = table[b], r.collapseNew,
       revealed == nil { fire[pid] = r }
  }
  seen = now
  for (pid, r) in fire { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { if revealed == nil { send(r.hide, to: pid, activate: r.activate) } } }
}
// Fast row hit testing while scrubbing, without repeating the full window-list scan.
Timer.scheduledTimer(withTimeInterval: 1.0 / 120, repeats: true) { _ in
  guard scrub != nil, let p = CGEvent(source: nil)?.location else { return }
  scrubTick(p)
}
RunLoop.main.run()
