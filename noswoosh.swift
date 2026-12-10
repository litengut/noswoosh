import Cocoa
import Carbon.HIToolbox
import ApplicationServices
import ObjectiveC.runtime

// noswoosh — instant macOS space switching (verified on macOS 26 and 27, Apple Silicon).
//
//   noswoosh            daemon: Ctrl+Left/Right OR a 3-finger swipe switch
//                       spaces instantly (no animation)
//   noswoosh setup      one-time system config (see below), needs no sudo
//   noswoosh teardown   undo the system config
//   noswoosh left       switch one space left and exit
//   noswoosh right      switch one space right and exit
//   noswoosh list       print current space / count
//   noswoosh follow-apps  add crossfades to the native app switcher (macOS 27)
//   noswoosh version    print version
//
// How it works: switching is a synthetic Dock-swipe gesture (technique from
// jurplel/InstantSpaceSwitcher, MIT) with near-zero progress and high velocity —
// it runs through the Dock's own pipeline (state stays consistent: the Dock is
// the sole authoritative owner of the Spaces model) but the animation has no
// distance to travel, so it is instant. Two input sources feed one switch core:
// a Ctrl+arrow hotkey, and an event tap that intercepts real 3-finger
// horizontal swipes and replaces them with the instant switch. Posting events
// requires Accessibility permission.
//
// Requires macOS 26.6+ on the 26 line: 26.0–26.5 has a WindowServer bug that
// drops the destination space's compositing surfaces on zero-travel switches
// (blank landings). No instant workaround exists from outside the Dock; the
// full investigation and every attempted mitigation are in GitHub issue #1.
//
// macOS 27 (Tahoe's successor) added validation: synthetic Dock swipes must
// carry a serialized raw IOHID queue payload in CGEvent field 4205, and each
// DockControl event must be paired with a companion gesture event. Without this
// the Dock silently ignores the event. The macOS 27 payload layout is
// reverse-engineered from joshuarli/iss (ISC). Everything 27-specific is gated
// behind `needsAugmentation`, so the verified macOS 26 path is untouched.
//
// `noswoosh setup` configures one thing: the system's animated Ctrl+arrow
// shortcuts (symbolic hotkeys 79/81) must be disabled or they consume the key
// combo first. Setup disables them live via SkyLight (defaults alone doesn't
// affect the running session) AND persists them in com.apple.symbolichotkeys
// for future logins. (For migration it also clears the legacy
// com.apple.dock workspaces-auto-swoosh override older versions set — see the
// yank guard below and the setup case for why we no longer touch it.)
//
// Build: swiftc noswoosh.swift -O -o noswoosh \
//          -F /System/Library/PrivateFrameworks -framework SkyLight

let noswooshVersion = "1.7.7"

// MARK: - Setup / teardown (system configuration, all user-level)

func runTool(_ path: String, _ arguments: [String]) -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    do {
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    } catch {
        return false
    }
}

// hotkey 79 = "move left a space" (ctrl+left, key code 123),
// hotkey 81 = "move right a space" (ctrl+right, key code 124)
func setCtrlArrowShortcuts(enabled: Bool) {
    // Live (WindowServer) state — resolved via dlsym; writing defaults alone
    // does not affect the running login session.
    typealias SetHotKeyFn = @convention(c) (Int32, Bool) -> Int32
    if let skylight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
       let sym = dlsym(skylight, "SLSSetSymbolicHotKeyEnabled") {
        let setEnabled = unsafeBitCast(sym, to: SetHotKeyFn.self)
        _ = setEnabled(79, enabled)
        _ = setEnabled(81, enabled)
    }
    // Persisted state for future logins.
    for (hotKey, keyCode) in [(79, 123), (81, 124)] {
        let entry = "{enabled = \(enabled ? 1 : 0); value = { parameters = (65535, \(keyCode), 8650752); type = standard; };}"
        _ = runTool("/usr/bin/defaults", ["write", "com.apple.symbolichotkeys",
                                          "AppleSymbolicHotKeys", "-dict-add",
                                          String(hotKey), entry])
    }
}

// MARK: - Private SkyLight reads (space bookkeeping only)

typealias CGSConnectionID = UInt32

@_silgen_name("SLSMainConnectionID")
func SLSMainConnectionID() -> CGSConnectionID

@_silgen_name("SLSCopyManagedDisplaySpaces")
func SLSCopyManagedDisplaySpaces(_ cid: CGSConnectionID) -> Unmanaged<CFArray>

@_silgen_name("SLSGetActiveSpace")
func SLSGetActiveSpace(_ cid: CGSConnectionID) -> UInt64

// Returns the union of spaces the given windows live on (mask 0x7 = all).
@_silgen_name("SLSCopySpacesForWindows")
func SLSCopySpacesForWindows(_ cid: CGSConnectionID, _ mask: Int32,
                             _ windows: CFArray) -> Unmanaged<CFArray>

let cid = SLSMainConnectionID()

struct SpaceInfo {
    let ids: [UInt64]
    let currentIndex: Int
    // "Display Identifier" of the display this list belongs to, so a prediction
    // made on one display is never applied to another's list.
    let display: String?
}

// UUID string of the display under the mouse cursor, in the same form as the
// "Display Identifier" values in SLSCopyManagedDisplaySpaces. A CGEvent's
// location is already in global CG coordinates, so this needs no flip from
// Cocoa's bottom-left origin.
func cursorDisplayUUID() -> String? {
    guard let location = CGEvent(source: nil)?.location else { return nil }
    var displayID = CGDirectDisplayID()
    var matched: UInt32 = 0
    guard CGGetDisplaysWithPoint(location, 1, &displayID, &matched) == .success,
          matched > 0,
          let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue()
    else { return nil }
    return CFUUIDCreateString(nil, uuid) as String
}

// Space list for the display the switch will actually land on, plus that
// display's current index in it. The list includes fullscreen spaces, which the
// swipe traverses too.
//
// The Dock routes a Dock-swipe to the display under the *mouse cursor*, not the
// one holding keyboard focus — native Ctrl+arrow routes the same way, so merely
// hovering a display makes it the target. SLSGetActiveSpace tracks keyboard
// focus instead, so clamping against it guards the wrong list whenever cursor
// and focus sit on different displays: it either deadens a legal keypress or
// lets through a swipe that rubber-bands. See issue #3.
func spaceInfo() -> SpaceInfo? {
    let displays = SLSCopyManagedDisplaySpaces(cid).takeRetainedValue() as! [[String: Any]]

    func info(_ display: [String: Any], current: UInt64) -> SpaceInfo? {
        guard let spaces = display["Spaces"] as? [[String: Any]] else { return nil }
        let ids = spaces.compactMap { ($0["id64"] as? NSNumber)?.uint64Value }
        guard let idx = ids.firstIndex(of: current) else { return nil }
        return SpaceInfo(ids: ids, currentIndex: idx,
                         display: display["Display Identifier"] as? String)
    }

    // Multi-display: ask the cursor's display for its own current space. Each
    // display dict already carries one, so this costs no extra private call.
    if displays.count > 1, let uuid = cursorDisplayUUID(),
       let display = displays.first(where: { ($0["Display Identifier"] as? String) == uuid }),
       let current = (display["Current Space"] as? [String: Any])?["id64"] as? NSNumber,
       let result = info(display, current: current.uint64Value) {
        return result
    }

    // One managed display — a single screen, or "Displays have separate Spaces"
    // off, where every screen shares one list — plus the fallback for a failed
    // cursor lookup. Byte-identical to the behavior before the fix.
    let active = SLSGetActiveSpace(cid)
    for display in displays {
        if let result = info(display, current: active) { return result }
    }
    return nil
}

// MARK: - macOS version gate

// Major version of the running OS — not the build SDK — or 0 if it can't be read.
// The IOHID payload gate below is the only thing that keys off this. (The yank guard
// used to as well, until 1.7.6 — see issue #15 for why that gate was wrong.)
func macOSMajorVersion() -> Int {
    var buf = [CChar](repeating: 0, count: 32)
    var size = buf.count
    guard sysctlbyname("kern.osproductversion", &buf, &size, nil, 0) == 0,
          let major = Int(String(cString: buf).split(separator: ".").first ?? "") else {
        return 0
    }
    return major
}
let macOSMajor = macOSMajorVersion()

// macOS 27+ validates synthetic Dock swipes against a serialized IOHID payload.
// NOSWOOSH_FORCE_AUGMENT=0/1 overrides for testing without a rebuild.
func computeNeedsAugmentation() -> Bool {
    if let force = ProcessInfo.processInfo.environment["NOSWOOSH_FORCE_AUGMENT"] {
        return force == "1"
    }
    return macOSMajor >= 27
}
let needsAugmentation = computeNeedsAugmentation()

// The macOS 27 posting sign is relative to "Natural scrolling" being ON
// (`com.apple.swipescrolldirection`, the default): with it OFF the Dock reads a
// posted swipe the other way round, so every switch goes backwards. Measured on a
// MacBook Air (M4) running 27.0 (26A428), toggling only this setting between runs:
//
//   natural ON   posting +1e-4 / +9999 -> one space LEFT,  -1e-4 / -9999 -> RIGHT
//   natural OFF  posting +1e-4 / +9999 -> one space RIGHT, -1e-4 / -9999 -> LEFT
//
// Only the posted sign moves. The reading side is right either way: with the setting
// off a rightward 3-finger swipe reports positive progress and natively lands one
// space right, with it on it reports negative and lands one space left — `isRightSwipe`
// maps both correctly, so it is deliberately left alone (see its comment).
//
// Gated to the 27 path: the pre-27 path is untested with the setting off.
let postedSwipeSign: Double = {
    guard needsAugmentation else { return 1 }
    let naturalScrolling = CFPreferencesCopyAppValue(
        "com.apple.swipescrolldirection" as CFString, kCFPreferencesAnyApplication) as? Bool ?? true
    return naturalScrolling ? 1 : -1
}()

// MARK: - Synthetic Dock-swipe gesture (undocumented CGEventFields)

func field(_ n: UInt32) -> CGEventField { unsafeBitCast(n, to: CGEventField.self) }
let fieldCGSEventType   = field(55)
let fieldGestureHIDType = field(110)
let fieldSwipeMask      = field(115)   // 27 payload
let fieldSwipeMotion    = field(123)
let fieldSwipeProgress  = field(124)
let fieldSwipePositionX = field(125)   // 27 payload
let fieldSwipePositionY = field(126)   // 27 payload
let fieldSwipeVelocityX = field(129)
let fieldSwipeVelocityY = field(130)
let fieldGesturePhase   = field(132)

let kCGSEventGesture: Int64 = 29
let kCGSEventDockControl: Int64 = 30
let kIOHIDEventTypeDockSwipe: Int64 = 23
let kCGGestureMotionHorizontal: Int64 = 1
let kRawIOHIDPayloadTag: Int = 4205    // 0x106D — CGEvent field carrying the blob
let gestureVelocity = 2000.0

enum GesturePhase: Int64 { case began = 1, changed = 2, ended = 4, cancelled = 8 }

// Synthetic events we post re-enter our own event tap; both paths tag them so
// the tap lets them straight back out. A tag travels with the event, so it also
// works across processes — which a counter could not, and that was #8: a running
// daemon intercepted the CLI's events and moved the wrong way.

// MARK: pre-27 path (macOS 26) — bare Dock-swipe, near-zero progress

// This path is correct on macOS 26.6+; on 26.0–26.5 WindowServer drops the
// destination's surfaces at commit (see the header note and issue #1, which
// also records the workarounds that were tried and rejected).

// Synthetic events identify themselves to our own event tap via this tag in
// the user-data field, so the tap passes them through instead of intercepting
// them. Real trackpad gestures carry 0 there.
let noswooshEventTag: Int64 = 0x4E53_5753 // 'NSWS'

func postDockSwipe(_ phase: GesturePhase, right: Bool) {
    guard let ev = CGEvent(source: nil) else { return }
    // Near-zero progress commits the switch with nothing left to animate.
    // NOTE: not FLT_TRUE_MIN — that subnormal flushes to zero (sign lost) in
    // the event pipeline on Apple Silicon, breaking direction; 1e-4 survives.
    let progress = 1e-4 * (right ? 1 : -1)
    let velocity = gestureVelocity * (right ? 1 : -1)
    ev.setIntegerValueField(fieldCGSEventType, value: kCGSEventDockControl)
    ev.setIntegerValueField(fieldGestureHIDType, value: kIOHIDEventTypeDockSwipe)
    ev.setIntegerValueField(fieldGesturePhase, value: phase.rawValue)
    ev.setDoubleValueField(fieldSwipeProgress, value: progress)
    ev.setIntegerValueField(fieldSwipeMotion, value: kCGGestureMotionHorizontal)
    ev.setDoubleValueField(fieldSwipeVelocityX, value: velocity)
    ev.setDoubleValueField(fieldSwipeVelocityY, value: velocity)
    ev.setIntegerValueField(.eventSourceUserData, value: noswooshEventTag)
    ev.post(tap: .cgSessionEventTap)
}

// MARK: macOS 27+ path — IOHID payload + companion pairs

func fixed1616(_ v: Double) -> Int32 {
    let f = Int32(truncatingIfNeeded: Int64(v * 65536.0))
    if f == 0 && v != 0 { return v > 0 ? 1 : -1 }
    return f
}

// Little-endian byte buffer helpers for the packed IOHID structs.
extension Array where Element == UInt8 {
    mutating func le(_ v: UInt16) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
    mutating func le(_ v: UInt32) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
    mutating func le(_ v: UInt64) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
    mutating func le(_ v: Int32)  { le(UInt32(bitPattern: v)) }
}

// Serialized IOHID queue payload macOS 27 validates the synthetic swipe against:
// a queue header, a fluid-touch gesture record, and (on motion/end) a velocity
// record. Layout reverse-engineered from joshuarli/iss.
func generateIOHIDPayload(_ ev: CGEvent) -> [UInt8] {
    let phase   = ev.getIntegerValueField(fieldGesturePhase)
    let motion  = ev.getIntegerValueField(fieldSwipeMotion)
    let progress = ev.getDoubleValueField(fieldSwipeProgress)
    let posX    = ev.getDoubleValueField(fieldSwipePositionX)
    let posY    = ev.getDoubleValueField(fieldSwipePositionY)
    let velX    = ev.getDoubleValueField(fieldSwipeVelocityX)
    let velY    = ev.getDoubleValueField(fieldSwipeVelocityY)
    let mask    = ev.getIntegerValueField(fieldSwipeMask)
    // The velocity record is required on macOS 27 (dropping it entirely stops the
    // switch), even when the velocities are zero on the non-ended phases.
    let includeVelocity = velX != 0 || velY != 0 || phase == GesturePhase.ended.rawValue

    var p = [UInt8]()
    // IOHIDSystemQueueElementHeader (28 bytes)
    let ts = ev.timestamp
    p.le(ts != 0 ? ts : mach_absolute_time())   // timestamp
    p.le(UInt64(0))                             // sender_id
    p.le(UInt32(0))                             // options
    p.le(UInt32(0))                             // attribute_length
    p.le(UInt32(includeVelocity ? 2 : 1))       // event_count
    // IOHIDFluidTouchGestureData (40 bytes): 16-byte base + fields
    p.le(UInt32(40))                            // base.size
    p.le(UInt32(23))                            // base.type = fluid-touch gesture
    p.le(UInt32((UInt32(truncatingIfNeeded: phase) & 0xFF) << 24)) // base.options
    p.append(0); p.append(0); p.append(0); p.append(0)            // base.depth + reserved[3]
    p.le(fixed1616(posX))                       // position_x
    p.le(fixed1616(posY))                       // position_y
    p.le(Int32(0))                              // position_z
    p.le(UInt32(truncatingIfNeeded: mask))      // swipe_mask
    p.le(UInt16(truncatingIfNeeded: motion))    // gesture_motion
    p.le(UInt16(3))                             // gesture_flavor = Dock primary
    p.le(fixed1616(progress))                   // swipe_progress
    if includeVelocity {
        // IOHIDVelocityEventData (28 bytes): 16-byte base + 3 fixed velocities
        p.le(UInt32(28))                        // base.size
        p.le(UInt32(9))                         // base.type = velocity
        p.le(UInt32(0))                         // base.options
        p.append(1); p.append(0); p.append(0); p.append(0)       // base.depth = 1 + reserved
        p.le(fixed1616(velX))                   // velocity_x
        p.le(fixed1616(velY))                   // velocity_y
        p.le(Int32(0))                          // velocity_z
    }
    return p
}

// Round-trip the event through its serialized form to append the raw IOHID
// payload under field 4205, which the plain setters cannot write.
func augment(_ ev: CGEvent) -> CGEvent? {
    guard let cf = ev.data else { return nil }
    var bytes = [UInt8](cf as Data)
    // Serialized-event format must be version 2 (header 00 00 00 02).
    guard bytes.count >= 4, bytes[0] == 0, bytes[1] == 0, bytes[2] == 0, bytes[3] == 2 else { return nil }
    let payload = generateIOHIDPayload(ev)
    let len = payload.count
    bytes.append(UInt8((len >> 8) & 0xFF))
    bytes.append(UInt8(len & 0xFF))
    bytes.append(UInt8((kRawIOHIDPayloadTag >> 8) & 0xFF))
    bytes.append(UInt8(kRawIOHIDPayloadTag & 0xFF))
    bytes.append(contentsOf: payload)
    return CGEvent(withDataAllocator: nil, data: Data(bytes) as CFData)
}

func makeAugmentedDockEvent(_ phase: GesturePhase, right: Bool) -> CGEvent? {
    guard let ev = CGEvent(source: nil) else { return nil }
    ev.setIntegerValueField(fieldCGSEventType, value: kCGSEventDockControl)
    ev.setIntegerValueField(fieldGestureHIDType, value: kIOHIDEventTypeDockSwipe)
    ev.setIntegerValueField(fieldGesturePhase, value: phase.rawValue)
    // Small but NOT near-zero progress. The ±9999 fling on .ended is what commits
    // the switch and finishes it in a single frame, so the magnitude here does not
    // decide whether the switch animates — it decides whether it lands *drawn*.
    //
    // 1.7.1–1.7.6 used 1e-4 (same as the pre-27 path) and on 27.0.1 (26A434) that
    // lands black: the Dock raises its transition snapshots, commits, and tears them
    // down within ~37ms with nothing having moved, and WindowServer then sometimes
    // never composites the destination space — not even its wallpaper. It sticks
    // through further switches until something forces a full redraw (Mission
    // Control). Same zero-travel race as issue #1 on 26.0–26.5 and the blank menu
    // bar in #9 on 27.0, now taking the whole space. Measured on a single 2560x1440
    // display, six spaces, Ctrl+arrow via osascript, black = settled frame luma < 8:
    //
    //   progress   black landings          transition (60fps capture)
    //   1e-4       8/20, 13/20, 3/10       0ms
    //   0.001      7/20                    —
    //   0.01       3/20                    —
    //   0.02       3/20                    —
    //   0.03       0/40                    ≤1 frame
    //   0.05       0/20, 0/40              ≤1 frame
    //   0.1        0/40, 0/20, 0/30 rapid  1 frame (~17ms)
    //   1.0        0/20, 0/20              1 frame
    //   native     0/20                    ~437ms slide, ~27 frames
    //
    // 0.1 sits ~5x above the last failing value and still cuts in one frame. Raise
    // it if the black comes back; lowering it toward 0 is what broke it. Verify
    // with scripts/landing-check.swift, which catches both a black landing and a
    // slide — an "it switched" check catches neither. Not 0 either way: `fixed1616`
    // would serialize it as 0 in the IOHID payload. The pre-27 path keeps 1e-4;
    // this race was not seen there on 26.6.
    // On the 27 path direction is inverted: rightward = negative progress.
    ev.setDoubleValueField(fieldSwipeProgress, value: (right ? -0.1 : 0.1) * postedSwipeSign)
    ev.setIntegerValueField(fieldSwipeMotion, value: kCGGestureMotionHorizontal)
    ev.setDoubleValueField(fieldSwipePositionX, value: 0.1)
    // A strong "fling" velocity on the terminal phase is what commits the switch.
    if phase == .ended {
        ev.setDoubleValueField(fieldSwipeVelocityX, value: (right ? -9999.0 : 9999.0) * postedSwipeSign)
    }
    return ev
}

// Post a DockControl event paired with its companion gesture event.
func postPair(_ dock: CGEvent) {
    guard let companion = CGEvent(source: nil) else { return }
    companion.setIntegerValueField(.eventSourceUserData, value: noswooshEventTag)
    companion.setIntegerValueField(fieldCGSEventType, value: kCGSEventGesture)
    dock.post(tap: .cgSessionEventTap)
    companion.post(tap: .cgSessionEventTap)
}

// MARK: - Switch core (both input sources call only this)

// The gesture commits asynchronously, so on rapid presses the space list can be
// stale. Trust our own prediction for a short window after a switch. macOS 27's
// list settles slower after a synthetic switch, so give it a wider window.
var predictedIndex: Int?
var predictedDisplay: String?
var predictionTime = Date.distantPast
let predictionWindow = needsAugmentation ? 0.4 : 0.25

func postSwitchGesture(right: Bool) {
    // A began/changed/ended sequence must complete; a partial one leaves the Dock
    // mid-gesture on a blank space. On the 27 path, build all three augmented
    // events up front and post nothing if any fails to build, so we never emit a
    // truncated sequence.
    if needsAugmentation {
        var events: [CGEvent] = []
        for phase in [GesturePhase.began, .changed, .ended] {
            guard let dock = makeAugmentedDockEvent(phase, right: right),
                  let aug = augment(dock) else { return }
            // Tag it like the 26 path so our tap lets it back out. Must be set
            // *after* augment(): the serialize/deserialize round-trip in there
            // drops eventSourceUserData, which is why the 27 path used to rely on
            // a counter instead — and why a running daemon then intercepted the
            // CLI's events and moved the wrong way (#8).
            aug.setIntegerValueField(.eventSourceUserData, value: noswooshEventTag)
            events.append(aug)
        }
        events.forEach(postPair)
    } else {
        postDockSwipe(.began, right: right)
        postDockSwipe(.changed, right: right)
        postDockSwipe(.ended, right: right)
    }
}

func switchSpace(right: Bool) {
    guard let info = spaceInfo() else {
        postSwitchGesture(right: right)
        return
    }
    var current = info.currentIndex
    // Prefer our prediction while the list may still be catching up, so a rapid
    // second switch is not blocked by a stale "you're at the edge" reading.
    // Only on the display it was made for; the cursor may have moved since.
    if let p = predictedIndex, predictedDisplay == info.display,
       Date().timeIntervalSince(predictionTime) < predictionWindow {
        current = p
    }
    let target = current + (right ? 1 : -1)
    // Clamp at first/last space to avoid the rubber-band bounce animation
    // (on macOS 27 this also spares the Dock a swipe it would only reject).
    guard target >= 0, target < info.ids.count else { return }
    postSwitchGesture(right: right)
    predictedIndex = target
    predictedDisplay = info.display
    predictionTime = Date()
}

// MARK: - Empty-desktop yank guard

// Landing on a space with no ordinary windows makes macOS pick some other app
// and activate it. If that app's window lives on a different space, ordering it
// in trips the Dock's window-order follow rule and you are yanked away ~400ms
// after landing — the Dock logs "switching to space N for window(...) ordered on
// non-visible space". This is macOS behavior, not ours: plain native switching
// does it too.
//
// The old fix was `workspaces-auto-swoosh -bool NO`, which stops the Dock from
// registering for that notification at all. But disassembling the Dock shows the
// rule's switcher has exactly ONE caller — that same notification block — so
// killing it also kills Dock-icon-follow (clicking a Dock icon to jump to the
// space its window is on). One pref, both behaviors; you cannot split them.
//
// So instead we let the Dock keep its rule and remove the *cause*: the moment we
// land somewhere with nothing to focus, we take activation ourselves. macOS
// still activates its pick (~at landing), but that app never gets to order its
// off-space window in first, so the follow never fires. Measured margin is
// ~380ms, which is why a plain notification observer is fast enough.
//
// Costs, both small: we are an .accessory app with no windows and no menu, so
// the menu bar stays with whatever macOS picked and nothing is visible; only
// keystrokes typed at an empty desktop go nowhere, which is where they were
// already going. Requires .accessory (not .prohibited) — a prohibited app
// cannot become active at all.
//
// Verified on macOS 26.6: 3/3 yanked without the guard, 0/3 with it. Re-verified on
// 27.0 (26A428) for issue #15: 8/8 without, 0/8 with. Three things that do NOT work,
// so don't "simplify" to them: parking a real window on the destination space
// (verified resident, still yanks — emptiness is the trigger, not the cause),
// activating BEFORE the switch (the switch re-activates macOS's pick at landing and
// wipes it out), and activating Finder instead of ourselves (6/6 yanked, to Finder's
// own window's space). It has to be on landing, and it has to be a windowless app.

// Is any ordinary (layer 0) window resident on this space?
func spaceHasWindows(_ spaceID: UInt64) -> Bool {
    let list = CGWindowListCopyWindowInfo([.excludeDesktopElements],
                                          kCGNullWindowID) as? [[String: Any]] ?? []
    let ids = list.compactMap { w -> UInt32? in
        guard (w[kCGWindowLayer as String] as? Int) == 0 else { return nil }
        return w[kCGWindowNumber as String] as? UInt32
    }
    guard !ids.isEmpty else { return false }
    let spaces = SLSCopySpacesForWindows(cid, 0x7, ids as CFArray)
        .takeRetainedValue() as? [NSNumber] ?? []
    return spaces.contains { $0.uint64Value == spaceID }
}

// 1.7.0-1.7.5 gated this off on 27, on the belief that 27 had fixed it at the source
// by always activating **Finder** on a windowless landing — Finder owns the desktop,
// so it has no off-space window to order in and the chain never starts. That was
// measured 4/4 in a VM with one browser parked on another space, and it is true only
// of that arrangement. On a real desktop 27 picks whichever app was most recently
// used, exactly like 26, and the yank is back. Measured on 27.0 (26A428) with a
// full-screen space next to an empty one: 8/8 switches ended on the wrong space with
// the guard off, 0/8 with it on (issue #15).
//
// Finder is not even reliably safe. Activating Finder *by hand* on a windowless
// landing yanked 6/6 times — to whichever space Finder's own window was on. The one
// app guaranteed to have no off-space window to order in is a windowless one, i.e.
// us, which is why the guard activates itself rather than handing focus to Finder.
//
// So the guard now runs on every version. Its cost on 27 is the same one it already
// pays on 26 and is smaller than it sounds: we have no windows and no menu, so the
// menu bar on that empty desktop still reads "Finder" — verified by screenshot on
// 27.0. NOSWOOSH_FORCE_YANK_GUARD=0/1 still overrides, for testing either side
// without a rebuild.
let yankGuardNeeded: Bool = {
    if let force = ProcessInfo.processInfo.environment["NOSWOOSH_FORCE_YANK_GUARD"] {
        return force == "1"
    }
    return true
}()

// Daemon-only: a CLI switch exits within 150ms, so claiming activation there
// would be pointless (and we would hand focus back on exit anyway).
func installYankGuard() {
    NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.activeSpaceDidChangeNotification,
        object: nil, queue: .main
    ) { _ in
        if !spaceHasWindows(SLSGetActiveSpace(cid)) {
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

// A real horizontal swipe's direction comes from its progress sign (on .changed)
// or velocity sign (on .ended). A real trackpad swipe to the right carries
// *positive* progress and velocity, on 26 and 27 alike — measured on 27.0
// (26A428) with a passive tap: +0.65 / +7.8 landed one space right, -0.57 / -7.2
// one space left, natively.
//
// This is deliberately NOT the sign we *post* on 27. `makeAugmentedDockEvent`
// must send negative-for-right there, confirmed in a 27.0 VM: forcing positive
// progress moved left and negative moved right, twice each. So on 27 the read
// and write sides use opposite conventions. That asymmetry is real — do not
// "tidy" it by making them agree.
//
// Flipping the reading side too (1.7.2 and earlier) inverts every trackpad swipe,
// while Ctrl+arrow keeps working because it never reads a real gesture. Don't
// re-add it.
//
// "Natural scrolling" mirrors the gesture itself, not this mapping: the same
// rightward 3-finger swipe reports +1.20 / +2.5 and lands one space right with the
// setting off, and -0.88 / -7.8 and lands one space left with it on (measured on
// 27.0, 26A428, passive tap). Both read correctly here, so `postedSwipeSign`
// corrects only the posting side.
func isRightSwipe(_ direction: Double) -> Bool {
    direction > 0
}

// MARK: - App switcher

private struct AppDisplaySpaces {
    let display: String
    let current: UInt64
    let spaces: [UInt64]

    static func read() -> [Self] {
        let displays = SLSCopyManagedDisplaySpaces(cid).takeRetainedValue() as? [[String: Any]] ?? []
        return displays.compactMap { display in
            guard let identifier = display["Display Identifier"] as? String,
                  let current = display["Current Space"] as? [String: Any],
                  let currentID = current["id64"] as? UInt64,
                  let spaces = display["Spaces"] as? [[String: Any]] else { return nil }
            return Self(display: identifier, current: currentID, spaces: spaces.compactMap { $0["id64"] as? UInt64 })
        }
    }
}

private let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)

private func skyLightFunction<T>(_ name: String, as type: T.Type) -> T? {
    guard let skyLight, let symbol = dlsym(skyLight, name) else { return nil }
    return unsafeBitCast(symbol, to: type)
}

private struct AppWindowQuery {
    private typealias Query = @convention(c) (CGSConnectionID, CFArray, Int32) -> Unmanaged<CFTypeRef>?
    private typealias CopyIterator = @convention(c) (CFTypeRef) -> Unmanaged<CFTypeRef>?
    private typealias Next = @convention(c) (CFTypeRef) -> Bool
    private typealias ID = @convention(c) (CFTypeRef) -> UInt32
    private typealias Attributes = @convention(c) (CFTypeRef) -> UInt64

    static func orderedWindows(for pid: pid_t) -> [CGWindowID] {
        let windows = CGWindowListCopyWindowInfo(.excludeDesktopElements, kCGNullWindowID) as? [[String: Any]] ?? []
        let candidates = windows.compactMap { window -> CGWindowID? in
            guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
                  let layer = window[kCGWindowLayer as String] as? Int, (0...8).contains(layer)
            else { return nil }
            return window[kCGWindowNumber as String] as? CGWindowID
        }
        // Off-Space windows can still be ordered in. kCGWindowIsOnscreen cannot
        // distinguish them from minimized windows, but the window attribute can.
        guard !candidates.isEmpty,
              let query = skyLightFunction("SLSWindowQueryWindows", as: Query.self),
              let copyIterator = skyLightFunction("SLSWindowQueryResultCopyWindows", as: CopyIterator.self),
              let next = skyLightFunction("SLSWindowIteratorAdvance", as: Next.self),
              let id = skyLightFunction("SLSWindowIteratorGetWindowID", as: ID.self),
              let attributes = skyLightFunction("SLSWindowIteratorGetAttributes", as: Attributes.self),
              let result = query(cid, candidates as CFArray, Int32(candidates.count))?.takeRetainedValue(),
              let iterator = copyIterator(result)?.takeRetainedValue() else { return [] }
        var orderedIn = Set<CGWindowID>()
        while next(iterator) {
            if attributes(iterator) & 0x2 != 0 { orderedIn.insert(id(iterator)) }
        }
        return candidates.filter { orderedIn.contains($0) }
    }

    static func destination(for pid: pid_t) -> (display: AppDisplaySpaces, space: UInt64)? {
        let displays = AppDisplaySpaces.read()
        let visible = Set(displays.map(\.current))
        var destination: (AppDisplaySpaces, UInt64)?
        for window in orderedWindows(for: pid) {
            let membership = SLSCopySpacesForWindows(cid, 0x7, [window] as CFArray)
                .takeRetainedValue() as? [UInt64] ?? []
            if !visible.isDisjoint(with: membership) { return nil }
            if destination == nil,
               let space = membership.first(where: { id in displays.contains { $0.spaces.contains(id) } }),
               let display = displays.first(where: { $0.spaces.contains(space) }) {
                destination = (display, space)
            }
        }
        return destination
    }
}

private struct AppSpaceJump {
    private typealias InitSpaces = @convention(c) (AnyObject, Selector, NSArray) -> Unmanaged<AnyObject>?
    private typealias InitDestination = @convention(c) (AnyObject, Selector, NSString, UInt64) -> Unmanaged<AnyObject>?
    private typealias Perform = @convention(c) (AnyObject, Selector) -> Void

    // The WindowManagement bridge method and operation ordering are from Flick,
    // which credits InstantSpaceSwitcher. See THIRD_PARTY_NOTICES.md.
    static func prepare(to space: UInt64, on display: AppDisplaySpaces) -> (() -> Void)? {
        let spacesSelector = NSSelectorFromString("initWithSpaces:")
        let destinationSelector = NSSelectorFromString("initWithDisplayIdentifier:spaceID:")
        let performSelector = NSSelectorFromString("performWithWMBridgeDelegate")
        let allocate = NSSelectorFromString("alloc")

        func method(on type: AnyClass, _ selector: Selector, signature: String) -> IMP? {
            guard let method = class_getInstanceMethod(type, selector),
                  let encoding = method_getTypeEncoding(method),
                  String(cString: encoding).filter({ !$0.isNumber }) == signature else { return nil }
            return method_getImplementation(method)
        }

        func visibilityOperation(_ name: String, _ spaces: [UInt64]) -> AnyObject? {
            guard let type = NSClassFromString(name),
                  let initializer = method(on: type, spacesSelector, signature: "@@:@"),
                  let object = (type as AnyObject).perform(allocate)?.takeUnretainedValue() else { return nil }
            return unsafeBitCast(initializer, to: InitSpaces.self)(object, spacesSelector, spaces as NSArray)?.takeRetainedValue()
        }

        guard let show = visibilityOperation("SLSBridgedShowSpacesOperation", [space]),
              let hide = visibilityOperation("SLSBridgedHideSpacesOperation", display.spaces.filter { $0 != space }),
              let type = NSClassFromString("SLSBridgedManagedDisplaySetCurrentSpaceOperation"),
              let initializer = method(on: type, destinationSelector, signature: "@@:@Q"),
              let object = (type as AnyObject).perform(allocate)?.takeUnretainedValue(),
              let activate = unsafeBitCast(initializer, to: InitDestination.self)(object, destinationSelector,
                            display.display as NSString, space)?.takeRetainedValue() else { return nil }
        let operations = [show, hide, activate]
        let implementations = operations.compactMap { operation -> IMP? in
            guard let type = object_getClass(operation) else { return nil }
            return method(on: type, performSelector, signature: "v@:")
        }
        guard implementations.count == operations.count else { return nil }
        return {
            for (operation, implementation) in zip(operations, implementations) {
                unsafeBitCast(implementation, to: Perform.self)(operation, performSelector)
            }
        }
    }
}

private final class SpaceCrossfade {
    static let durationMilliseconds = 90

    private typealias Create = @convention(c) (CGSConnectionID, UnsafeRawPointer, UnsafeMutablePointer<Int32>) -> Int32
    private typealias Invoke = @convention(c) (CGSConnectionID, Int32, Float) -> Int32
    private typealias Release = @convention(c) (CGSConnectionID, Int32) -> Int32

    private struct Spec {
        var reserved: UInt32 = 0
        var type: UInt32 = 1 // fade
        var option: UInt32 = 0
        var window: UInt32 = 0 // all windows
        var background: UnsafeRawPointer? = nil
    }

    private let transition: Int32
    private let invoke: Invoke
    private let release: Release

    init?() {
        guard let create = skyLightFunction("SLSNewTransition", as: Create.self),
              let invoke = skyLightFunction("SLSInvokeTransition", as: Invoke.self),
              let release = skyLightFunction("SLSReleaseTransition", as: Release.self) else { return nil }
        var spec = Spec()
        var transition: Int32 = 0
        guard create(cid, &spec, &transition) == 0, transition != 0 else { return nil }
        self.transition = transition
        self.invoke = invoke
        self.release = release
    }

    func dissolve() -> Bool {
        let duration = Float(Self.durationMilliseconds) / 1_000
        guard invoke(cid, transition, duration) == 0 else { return false }
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(duration)) { withExtendedLifetime(self) {} }
        return true
    }

    deinit { _ = release(cid, transition) }
}

private final class AppSwitcher {
    private struct ReturnRoute {
        let from: pid_t
        let space: UInt64
        let previous: NSRunningApplication
    }

    private let workspace = NSWorkspace.shared
    private var observer: NSObjectProtocol?
    private var tap: CFMachPort?
    private var optionAlias = false
    private var wantsApp = false
    private var singleForwardTab = false
    private var shortcutSource: NSRunningApplication?
    private var returnRoute: ReturnRoute?
    private var expires = 0.0
    private var pendingSpace: UInt64?

    func start() -> Bool {
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) | (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                     options: .defaultTap, eventsOfInterest: mask, callback: { proxy, type, event, context in
                         guard let context else { return Unmanaged.passUnretained(event) }
                         return Unmanaged<AppSwitcher>.fromOpaque(context).takeUnretainedValue()
                             .keyboardEvent(proxy, type, event)
                     }, userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return false }
        self.tap = tap
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        observer = workspace.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                      object: nil, queue: .main) { [weak self] notification in
            if let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                self?.activated(app)
            }
        }
        return true
    }

    private func keyboardEvent(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent> {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            optionAlias = false
            wantsApp = false
            singleForwardTab = false
            shortcutSource = nil
            expires = 0
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }

        let key = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        let tab = type == .keyDown && key == kVK_Tab && flags.intersection([.maskControl, .maskSecondaryFn]).isEmpty
        if tab && flags.contains(.maskAlternate) && !flags.contains(.maskCommand) && !optionAlias,
           let commandDown = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Command), keyDown: true) {
            optionAlias = true
            commandDown.type = .flagsChanged
            commandDown.flags = flags.subtracting(.maskAlternate).union(.maskCommand)
            commandDown.tapPostEvent(proxy)
        }
        if tab && (optionAlias || flags.contains(.maskCommand)) {
            singleForwardTab = !wantsApp && !flags.contains(.maskShift)
            if !wantsApp { shortcutSource = workspace.frontmostApplication }
            wantsApp = true
            expires = 0
        } else if type == .keyDown && key == kVK_Escape {
            wantsApp = false
            singleForwardTab = false
            shortcutSource = nil
            expires = 0
        } else if type == .keyDown || type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown {
            singleForwardTab = false
        }

        if optionAlias {
            if type == .flagsChanged && !flags.contains(.maskAlternate) {
                optionAlias = false
                event.setIntegerValueField(.keyboardEventKeycode, value: Int64(kVK_Command))
            } else {
                event.flags = flags.subtracting(.maskAlternate).union(.maskCommand)
            }
        }
        if wantsApp && type == .flagsChanged && !optionAlias && !event.flags.contains(.maskCommand) {
            wantsApp = false
            if !singleForwardTab || !returnToPreviousApp(proxy) {
                expires = ProcessInfo.processInfo.systemUptime + 0.75
            }
        }
        return Unmanaged.passUnretained(event)
    }

    private func returnToPreviousApp(_ proxy: CGEventTapProxy) -> Bool {
        // On a single forward Tab, the native picker selects the previously
        // active app. When leaving a full-screen Space, the Dock can start
        // its slide as that app orders its window in, before didActivate arrives.
        // Only take over once we have observed the app pair and know its Space.
        guard pendingSpace == nil, let route = returnRoute,
              shortcutSource?.processIdentifier == route.from,
              workspace.frontmostApplication?.processIdentifier == route.from,
              SLSGetActiveSpace(cid) == route.space, !route.previous.isTerminated,
              let (display, target) = AppWindowQuery.destination(for: route.previous.processIdentifier),
              let jump = AppSpaceJump.prepare(to: target, on: display),
              let cancelDown = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Escape), keyDown: true),
              let cancelUp = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Escape), keyDown: false)
        else { return false }
        cancelDown.flags = .maskCommand
        cancelUp.flags = .maskCommand
        cancelDown.tapPostEvent(proxy)
        cancelUp.tapPostEvent(proxy)
        returnRoute = nil
        pendingSpace = target
        let source = shortcutSource
        DispatchQueue.main.async {
            self.transition(to: target, on: display, app: route.previous, from: source, jump: jump, returning: true)
        }
        return true
    }

    private func activated(_ app: NSRunningApplication) {
        // Only a switcher selection should follow an app. In particular, ignore
        // the applications activated by a swipe, the Dock or our own jump.
        guard pendingSpace == nil, app.activationPolicy == .regular else { return }
        if app.processIdentifier != returnRoute?.from { returnRoute = nil }
        guard !wantsApp, ProcessInfo.processInfo.systemUptime <= expires else { return }
        expires = 0
        guard let (display, target) = AppWindowQuery.destination(for: app.processIdentifier),
              let jump = AppSpaceJump.prepare(to: target, on: display) else { return }
        pendingSpace = target
        transition(to: target, on: display, app: app, from: shortcutSource, jump: jump, returning: false)
    }

    private func transition(to target: UInt64, on display: AppDisplaySpaces, app: NSRunningApplication,
                            from source: NSRunningApplication?, jump: () -> Void, returning: Bool) {
        let fade = SpaceCrossfade()
        jump()
        finishJump(to: target, on: display.display, app: app, from: source, fade: fade, returning: returning,
                   deadline: ProcessInfo.processInfo.systemUptime + 0.3)
    }

    private func finishJump(to target: UInt64, on display: String, app: NSRunningApplication,
                            from source: NSRunningApplication?, fade: SpaceCrossfade?, returning: Bool,
                            deadline: TimeInterval) {
        if AppDisplaySpaces.read().contains(where: { $0.display == display && $0.current == target }) {
            if !app.isTerminated && !app.isActive { app.activate() }
            if let source, source.activationPolicy == .regular, source.processIdentifier != app.processIdentifier {
                returnRoute = ReturnRoute(from: app.processIdentifier, space: target, previous: source)
            }
            pendingSpace = nil
            let crossfaded = fade?.dissolve() == true
            if returning && crossfaded {
                log("crossfaded back to the previous app's Space")
            } else {
                log(crossfaded ? "crossfaded to the app's Space" : "switched to the app's Space (crossfade unavailable)")
            }
        } else if ProcessInfo.processInfo.systemUptime < deadline {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) {
                self.finishJump(to: target, on: display, app: app, from: source, fade: fade,
                                returning: returning, deadline: deadline)
            }
        } else {
            pendingSpace = nil
            if returning && !app.isTerminated { app.activate() }
            log("the app's Space did not become active")
        }
    }
}

// MARK: - CLI modes

let args = CommandLine.arguments
if args.count > 1 {
    switch args[1] {
    case "list":
        if let info = spaceInfo() {
            print("space \(info.currentIndex + 1) of \(info.ids.count)")
        }
        exit(0)
    case "left", "right":
        switchSpace(right: args[1] == "right")
        // brief grace so the gesture events flush before exit
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        exit(0)
    case "setup":
        setCtrlArrowShortcuts(enabled: false)
        // Versions 1.6.4 and earlier disabled the Dock's window-order space-follow
        // (workspaces-auto-swoosh) to suppress the empty-desktop yank. That also
        // killed Dock-icon-follow, because the Dock runs both off the same
        // notification. The daemon's yank guard handles the yank directly now, so
        // leave the pref at the macOS default. Clear an override a prior version
        // left — restarting the Dock only if we actually removed one, so a fresh
        // install gets no gratuitous restart.
        if runTool("/usr/bin/defaults", ["delete", "com.apple.dock", "workspaces-auto-swoosh"]) {
            _ = runTool("/usr/bin/killall", ["Dock"])
        }
        print("""
        noswoosh setup complete:
          - system animated Ctrl+arrow shortcuts disabled (live + persisted)
        Remaining: start the daemon (brew services start noswoosh, or the
        LaunchAgent from install.sh) and grant it Accessibility permission.
        """)
        exit(0)
    case "teardown":
        setCtrlArrowShortcuts(enabled: true)
        print("noswoosh teardown complete: system Ctrl+arrow shortcuts re-enabled.")
        exit(0)
    case "version", "--version":
        print("noswoosh \(noswooshVersion)")
        exit(0)
    case "follow-apps":
        guard macOSMajor >= 27 else {
            log("app-switcher crossfades require macOS 27 or later")
            exit(1)
        }
        guard CFPreferencesCopyValue("AppleSpacesSwitchOnActivate" as CFString, kCFPreferencesAnyApplication,
                    kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? Bool == false else {
            log("turn off ‘When switching to an application, switch to a Space with open windows for the application’ in System Settings > Desktop & Dock")
            exit(1)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let switcher = AppSwitcher()
        guard switcher.start() else {
            log("could not watch the app-switcher keys; grant Accessibility permission and try again")
            exit(1)
        }
        log("app-switcher crossfades ready (\(SpaceCrossfade.durationMilliseconds) ms, Command+Tab or Option+Tab)")
        withExtendedLifetime(switcher) { app.run() }
        exit(0)
    default:
        FileHandle.standardError.write("usage: noswoosh [left | right | list | setup | teardown | follow-apps | version]\n".data(using: .utf8)!)
        exit(1)
    }
}

// MARK: - Daemon mode

func log(_ message: String) {
    FileHandle.standardError.write("noswoosh: \(message)\n".data(using: .utf8)!)
}

// Accessibility trust is evaluated when the process starts and cached for its
// lifetime, so a grant made while we are running does not take effect. Rather
// than making the user restart the daemon by hand, poll and exit once trusted:
// the LaunchAgent sets KeepAlive, so launchd immediately starts a fresh process
// that picks the grant up. Run outside launchd there is nothing to restart us,
// so say so instead.
let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
if !AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary) {
    log("waiting for Accessibility permission (System Settings > Privacy & Security > Accessibility)")
    var secondsWaited = 0
    var openedSettings = false
    Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
        if AXIsProcessTrusted() {
            if getppid() == 1 {
                log("Accessibility granted — restarting to apply it")
            } else {
                log("Accessibility granted — restart noswoosh to apply it")
            }
            exit(0)
        }
        secondsWaited += 1
        // The system prompt above already offers an "Open System Settings" button.
        // Give it a chance; if it was dismissed we are a background agent with no
        // UI, and the only remaining signal is a log file nobody opens — so take
        // the user to the pane directly, once.
        if secondsWaited == 15, !openedSettings {
            openedSettings = true
            let pane = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
            if let url = URL(string: pane), NSWorkspace.shared.open(url) {
                log("opened System Settings > Privacy & Security > Accessibility")
            }
        }
    }
}

let app = NSApplication.shared
// .accessory, not .prohibited: no Dock icon and no Cmd-Tab entry either way, but
// a prohibited app cannot become active, which the yank guard depends on.
app.setActivationPolicy(.accessory)
if yankGuardNeeded {
    installYankGuard()
} else {
    log("empty-desktop yank guard off (forced by NOSWOOSH_FORCE_YANK_GUARD)")
}

// Input source 1: Ctrl+Left / Ctrl+Right hotkey.
var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                              eventKind: UInt32(kEventHotKeyPressed))
InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
    var hotKeyID = EventHotKeyID()
    GetEventParameter(event, EventParamName(kEventParamDirectObject),
                      EventParamType(typeEventHotKeyID), nil,
                      MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
    switchSpace(right: hotKeyID.id == 2)
    return noErr
}, 1, &eventType, nil, nil)

for (id, keyCode) in [(UInt32(1), UInt32(kVK_LeftArrow)), (UInt32(2), UInt32(kVK_RightArrow))] {
    var ref: EventHotKeyRef?
    let hotKeyID = EventHotKeyID(signature: OSType(0x5350_5357), id: id) // 'SPSW'
    let status = RegisterEventHotKey(keyCode, UInt32(controlKey), hotKeyID,
                                     GetApplicationEventTarget(), 0, &ref)
    if status != noErr {
        log("could not register Ctrl+arrow hotkey (status \(status))")
    }
}

// Input source 2: intercept real 3-finger horizontal swipes and replace them
// with the instant switch. Direction is read from progress (Changed) or, for
// discrete swipes that skip Changed, velocity (Ended). Vertical swipes (Mission
// Control, App Exposé) and everything else pass through untouched.
var swipeTracking = false
var swipeFired = false
var swipeTap: CFMachPort?

func resetSwipeState() { swipeTracking = false; swipeFired = false }

let swipeCallback: CGEventTapCallBack = { _, type, ev, _ in
    let pass = Unmanaged.passUnretained(ev)

    if type == .tapDisabledByUserInput || type == .tapDisabledByTimeout {
        resetSwipeState()
        if AXIsProcessTrusted(), let t = swipeTap { CGEvent.tapEnable(tap: t, enable: true) }
        return pass
    }

    let et = ev.getIntegerValueField(fieldCGSEventType)

    // Let our own synthetic events through without re-intercepting them.
    if (et == kCGSEventDockControl || et == kCGSEventGesture)
        && ev.getIntegerValueField(.eventSourceUserData) == noswooshEventTag {
        return pass
    }

    if et == kCGSEventDockControl
        && ev.getIntegerValueField(fieldGestureHIDType) == kIOHIDEventTypeDockSwipe
        && ev.getIntegerValueField(fieldSwipeMotion) == kCGGestureMotionHorizontal {
        let phase = ev.getIntegerValueField(fieldGesturePhase)
        switch phase {
        case GesturePhase.began.rawValue:
            swipeTracking = true; swipeFired = false
            return nil
        case GesturePhase.changed.rawValue:
            if swipeTracking && !swipeFired {
                let p = ev.getDoubleValueField(fieldSwipeProgress)
                if p != 0 { swipeFired = true; switchSpace(right: isRightSwipe(p)) }
            }
            return swipeTracking ? nil : pass
        case GesturePhase.ended.rawValue:
            let wasTracking = swipeTracking
            if swipeTracking && !swipeFired {
                let v = ev.getDoubleValueField(fieldSwipeVelocityX)
                if v != 0 { switchSpace(right: isRightSwipe(v)) }
            }
            resetSwipeState()
            // On macOS 27 let the real terminal event through (fields cleared) so
            // the Dock can close its native gesture state after our synthetic
            // sequence already switched.
            if needsAugmentation && wasTracking {
                ev.setDoubleValueField(fieldSwipeVelocityX, value: 0)
                ev.setDoubleValueField(fieldSwipeVelocityY, value: 0)
                ev.setDoubleValueField(fieldSwipeProgress, value: 0)
                return pass
            }
            return wasTracking ? nil : pass
        case GesturePhase.cancelled.rawValue:
            resetSwipeState()
            return nil
        default:
            return swipeTracking ? nil : pass
        }
    }

    // Suppress companion gesture events belonging to a swipe we're intercepting.
    if et == kCGSEventGesture && swipeTracking { return nil }
    return pass
}

// Tap the private DockControl (30) and companion gesture (29) event types.
let swipeMask = (CGEventMask(1) << kCGSEventGesture) | (CGEventMask(1) << kCGSEventDockControl)
if let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                               options: .defaultTap, eventsOfInterest: swipeMask,
                               callback: swipeCallback, userInfo: nil) {
    swipeTap = tap
    let src = CFMachPortCreateRunLoopSource(nil, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    // The callback re-enables the tap when the system disables it, but a disable
    // can arrive without a callback under load. Poll as a backstop so swipes never
    // silently die until the next relaunch.
    Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { _ in
        if AXIsProcessTrusted(), !CGEvent.tapIsEnabled(tap: tap) {
            CGEvent.tapEnable(tap: tap, enable: true)
            log("re-enabled swipe event tap")
        }
    }
} else {
    // Fails when not (yet) trusted; the Accessibility poll above restarts us
    // once granted, and the fresh process creates the tap successfully.
    log("could not create swipe event tap (Accessibility not granted yet?)")
}

app.run()
