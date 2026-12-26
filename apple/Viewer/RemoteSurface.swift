import MetalKit
import QuartzCore
import SwiftUI

// BEGIN PhysicalBackspaceRepeat
// Pure scheduling state: one immediate physical down, then at most one repeat
// per timer callback. A delayed callback never catches up missed intervals.
struct PhysicalBackspaceRepeat {
    private(set) var held = false
    private(set) var deadline: Double?
    static let delay = 0.45
    static let interval = 0.05

    mutating func begin(at now: Double, plain: Bool) -> Bool {
        guard !held else { return false }
        held = true
        deadline = plain ? now + Self.delay : nil
        return true
    }

    mutating func suppress() { deadline = nil }
    mutating func cancel() { held = false; deadline = nil }

    mutating func tick(at now: Double) -> Bool {
        guard let deadline, now >= deadline else { return false }
        self.deadline = now + Self.interval
        return true
    }
}

// END PhysicalBackspaceRepeat

struct TrackpadAcceleration {
    static func apply(delta: CGPoint, viewSize: CGSize, current: CGPoint) -> CGPoint {
        let base = max(1.0, min(viewSize.width, viewSize.height))
        let speed = hypot(delta.x, delta.y)
        let gain = min(2.4, max(0.85, 0.85 + speed * 0.045))
        let nextX = current.x + (delta.x * gain) / base
        let nextY = current.y + (delta.y * gain) / base
        return CGPoint(x: min(1.0, max(0.0, nextX)), y: min(1.0, max(0.0, nextY)))
    }
}

#if os(macOS)
import AppKit

struct RemoteSurface: NSViewRepresentable {
    let session: ViewerSession
    let renderer: VideoRenderer
    var panning = false

    func makeNSView(context: Context) -> RemoteVideoView {
        RemoteVideoView(session: session, renderer: renderer)
    }

    func updateNSView(_ view: RemoteVideoView, context: Context) {
        view.setPanning(panning)
    }
}

final class RemoteVideoView: MTKView {
    private weak var session: ViewerSession?
    private var lastPoints: [Int: CGPoint] = [:]
    private var heldModifiers: Set<UInt16> = []
    private var panning = false
    private var panAnchor: CGPoint?

    func setPanning(_ value: Bool) {
        guard panning != value else { return }
        releaseInput()
        panAnchor = nil
        panning = value
    }
    private struct Modifier {
        let flag: NSEvent.ModifierFlags
        let sideMask: UInt

        init(_ flag: NSEvent.ModifierFlags, sideMask: UInt = 0) {
            self.flag = flag
            self.sideMask = sideMask
        }
    }

    // The device-specific masks are NX_DEVICE*KEYMASK values from IOLLEvent.h.
    private static let modifierKeys: [UInt16: Modifier] = [
        54: Modifier(.command, sideMask: 0x0010), 55: Modifier(.command, sideMask: 0x0008),
        56: Modifier(.shift, sideMask: 0x0002), 57: Modifier(.capsLock),
        58: Modifier(.option, sideMask: 0x0020), 59: Modifier(.control, sideMask: 0x0001),
        60: Modifier(.shift, sideMask: 0x0004), 61: Modifier(.option, sideMask: 0x0040),
        62: Modifier(.control, sideMask: 0x2000), 63: Modifier(.function)
    ]
    private static let allSideMasks = modifierKeys.values.reduce(UInt(0)) { $0 | $1.sideMask }

    init(session: ViewerSession, renderer: VideoRenderer) {
        self.session = session
        super.init(frame: .zero, device: renderer.device)
        configureVideo(renderer)
    }

    required init(coder: NSCoder) { fatalError("Use init(session:renderer:)") }
    override var acceptsFirstResponder: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        let previousSize = bounds.size
        super.setFrameSize(newSize)
        if bounds.size != previousSize, !lastPoints.isEmpty { releaseInput() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        guard !panning else { return }
        if let point = mapped(event) { session?.pointer("move", at: point, modifiers: modifiers(event)) }
    }

    override func mouseDown(with event: NSEvent) {
        if panning { panAnchor = convert(event.locationInWindow, from: nil); return }
        handleDown(event, button: 0)
    }
    override func rightMouseDown(with event: NSEvent) { handleDown(event, button: 1) }
    override func otherMouseDown(with event: NSEvent) { if event.buttonNumber == 2 { handleDown(event, button: 2) } }
    override func mouseUp(with event: NSEvent) {
        if panning { panAnchor = nil; return }
        handleUp(event, button: 0)
    }
    override func rightMouseUp(with event: NSEvent) { handleUp(event, button: 1) }
    override func otherMouseUp(with event: NSEvent) { if event.buttonNumber == 2 { handleUp(event, button: 2) } }
    override func mouseDragged(with event: NSEvent) {
        if panning {
            let current = convert(event.locationInWindow, from: nil)
            if let previous = panAnchor {
                session?.renderer?.pan(by: CGPoint(x: current.x - previous.x,
                    y: isFlipped ? current.y - previous.y : previous.y - current.y), in: bounds.size)
            }
            panAnchor = current
            return
        }
        handleDrag(event, button: 0)
    }
    override func rightMouseDragged(with event: NSEvent) { handleDrag(event, button: 1) }
    override func otherMouseDragged(with event: NSEvent) { if event.buttonNumber == 2 { handleDrag(event, button: 2) } }

    override func scrollWheel(with event: NSEvent) {
        guard !panning else { return }
        guard let point = mapped(event) else { return }
        let factor = event.hasPreciseScrollingDeltas ? 1.0 : 10.0
        session?.scroll(dx: event.scrollingDeltaX * factor, dy: event.scrollingDeltaY * factor,
                        at: point, modifiers: modifiers(event))
    }

    override func keyDown(with event: NSEvent) {
        guard !panning else { return }
        session?.key(event.keyCode, down: true, modifiers: modifiers(event))
    }

    override func keyUp(with event: NSEvent) {
        guard !panning else { return }
        session?.key(event.keyCode, down: false, modifiers: modifiers(event))
    }

    override func flagsChanged(with event: NSEvent) {
        guard !panning else { return }
        let code = event.keyCode
        guard let modifier = Self.modifierKeys[code] else { return }
        let rawFlags = event.modifierFlags.rawValue
        let wasDown = heldModifiers.contains(code)
        let down: Bool
        if modifier.sideMask != 0, rawFlags & Self.allSideMasks != 0 {
            down = rawFlags & modifier.sideMask != 0
        } else if modifier.sideMask != 0 {
            // Synthetic events can omit the per-side flags.
            down = event.modifierFlags.contains(modifier.flag) && !wasDown
        } else {
            down = event.modifierFlags.contains(modifier.flag)
        }
        guard down != wasDown else { return }
        if down {
            heldModifiers.insert(code)
        } else {
            heldModifiers.remove(code)
        }
        session?.key(code, down: down, modifiers: modifiers(event))
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: window)
            if window !== newWindow { releaseInput() }
        }
        if let newWindow {
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowResignedKey), name: NSWindow.didResignKeyNotification, object: newWindow
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowChangedScreen), name: NSWindow.didChangeScreenNotification, object: newWindow
            )
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateRefreshRate(window?.screen?.maximumFramesPerSecond, session: session)
        #if DEBUG
        reportRenderConfiguration(to: session)
        #endif
    }

    @objc private func windowChangedScreen(_ notification: Notification) {
        updateRefreshRate(window?.screen?.maximumFramesPerSecond, session: session)
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        releaseInput()
        return true
    }

    @objc private func windowResignedKey(_ notification: Notification) {
        releaseInput()
    }

    private func releaseInput() {
        heldModifiers.removeAll()
        lastPoints.removeAll()
        panAnchor = nil
        session?.releaseAll()
    }

    private func modifiers(_ event: NSEvent) -> UInt64 {
        let supported: NSEvent.ModifierFlags = [.capsLock, .shift, .control, .option, .command, .numericPad, .help, .function]
        return UInt64(event.modifierFlags.intersection(supported).rawValue)
    }

    private func mapped(_ event: NSEvent) -> CGPoint? {
        let point = convert(event.locationInWindow, from: nil)
        return normalized(CGPoint(x: point.x, y: isFlipped ? point.y : bounds.height - point.y), session: session)
    }

    private func handleDown(_ event: NSEvent, button: Int) {
        guard !panning, session?.connected == true, let point = mapped(event) else { return }
        window?.makeFirstResponder(self)
        lastPoints[button] = point
        session?.pointer("down", at: point, button: button, modifiers: modifiers(event))
    }

    private func handleDrag(_ event: NSEvent, button: Int) {
        guard lastPoints[button] != nil, let point = mapped(event) else { return }
        lastPoints[button] = point
        session?.pointer("move", at: point, modifiers: modifiers(event))
    }

    private func handleUp(_ event: NSEvent, button: Int) {
        guard let last = lastPoints.removeValue(forKey: button) else { return }
        session?.pointer("up", at: mapped(event) ?? last, button: button, modifiers: modifiers(event))
    }
}
#else
import UIKit
import UIKit.UIGestureRecognizerSubclass
import AVFoundation
import GameController
import IOSurface
import ObjectiveC.runtime
#if DEBUG
import os.log
#endif

#if DEBUG
enum AVFocusCheckAction {
    case requestRemote, focusLocal, clearLocal
}

private let usesOpaqueRendering = ProcessInfo.processInfo.environment["EIGHTREMOTE_OPAQUE_RENDER"] == "1"
#endif

@MainActor
private enum PointerLockSwizzle {
    weak static var activeRemoteVC: RemoteSurfaceViewController?
    private static var swizzledClasses: Set<ObjectIdentifier> = []
    private static var swizzledPrefersClasses: Set<ObjectIdentifier> = []

    static func installIfNeeded(for vc: UIViewController? = nil) {
        swizzle(UIViewController.self)
        swizzlePrefersPointerLocked(UIViewController.self)
        var current = vc
        while let node = current {
            let cls: AnyClass = type(of: node)
            swizzle(cls)
            swizzlePrefersPointerLocked(cls)
            current = node.parent
        }
    }

    private static func swizzle(_ cls: AnyClass) {
        let classID = ObjectIdentifier(cls)
        guard !swizzledClasses.contains(classID) else { return }
        let selector = #selector(getter: UIViewController.childViewControllerForPointerLock)
        guard let method = class_getInstanceMethod(cls, selector) else { return }
        let existingIMP = method_getImplementation(method)
        if let superCls = class_getSuperclass(cls),
           let superMethod = class_getInstanceMethod(superCls, selector),
           method_getImplementation(superMethod) == existingIMP {
            swizzledClasses.insert(classID)
            return
        }
        swizzledClasses.insert(classID)
        let block: @convention(block) (UIViewController) -> UIViewController? = { vc in
            MainActor.assumeIsolated {
                if !(vc is RemoteSurfaceViewController) {
                    if let target = Self.findRequestingDescendant(in: vc) {
                        return target
                    }
                    if let active = Self.activeRemoteVC,
                       active.pointerLockRequested,
                       let window = active.viewIfLoaded?.window,
                       window === vc.viewIfLoaded?.window {
                        return active
                    }
                }
                typealias Fn = @convention(c) (UIViewController, Selector) -> UIViewController?
                let fn = unsafeBitCast(existingIMP, to: Fn.self)
                return fn(vc, selector)
            }
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    private static func swizzlePrefersPointerLocked(_ cls: AnyClass) {
        if cls === RemoteSurfaceViewController.self { return }
        let classID = ObjectIdentifier(cls)
        guard !swizzledPrefersClasses.contains(classID) else { return }
        let selector = #selector(getter: UIViewController.prefersPointerLocked)
        guard let method = class_getInstanceMethod(cls, selector) else { return }
        let existingIMP = method_getImplementation(method)
        if let superCls = class_getSuperclass(cls),
           let superMethod = class_getInstanceMethod(superCls, selector),
           method_getImplementation(superMethod) == existingIMP {
            swizzledPrefersClasses.insert(classID)
            return
        }
        swizzledPrefersClasses.insert(classID)
        let block: @convention(block) (UIViewController) -> Bool = { vc in
            MainActor.assumeIsolated {
                if !(vc is RemoteSurfaceViewController),
                   let active = Self.activeRemoteVC,
                   active.pointerLockRequested,
                   let window = active.viewIfLoaded?.window,
                   window === vc.viewIfLoaded?.window {
                    return true
                }
                typealias Fn = @convention(c) (UIViewController, Selector) -> Bool
                let fn = unsafeBitCast(existingIMP, to: Fn.self)
                return fn(vc, selector)
            }
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    private static func findRequestingDescendant(in vc: UIViewController) -> RemoteSurfaceViewController? {
        for child in vc.children {
            if let remote = child as? RemoteSurfaceViewController, remote.pointerLockRequested {
                return remote
            }
            if let nested = findRequestingDescendant(in: child) {
                return nested
            }
        }
        return nil
    }
}

final class RemoteSurfaceViewController: UIViewController {
    let videoView: RemoteVideoView
    private var forwardingPresses = false
    var pointerLockRequested = false {
        didSet {
            guard oldValue != pointerLockRequested else { return }
            refreshPointerLock()
        }
    }

    init(session: ViewerSession, renderer: VideoRenderer) {
        self.videoView = RemoteVideoView(session: session, renderer: renderer)
        super.init(nibName: nil, bundle: nil)
        PointerLockSwizzle.activeRemoteVC = self
        PointerLockSwizzle.installIfNeeded(for: self)
        self.videoView.onRequestPointerLockRefresh = { [weak self] in
            self?.refreshPointerLock()
        }
    }

    required init?(coder: NSCoder) { fatalError("Use init(session:renderer:)") }

    override func loadView() {
        view = videoView
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if parent != nil {
            PointerLockSwizzle.activeRemoteVC = self
            refreshPointerLock()
            videoView.syncPointerLockState()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        PointerLockSwizzle.activeRemoteVC = self
        refreshPointerLock()
        videoView.syncPointerLockState()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if (isBeingDismissed || isMovingFromParent || view.window == nil),
           PointerLockSwizzle.activeRemoteVC === self {
            PointerLockSwizzle.activeRemoteVC = nil
        }
    }

    override var prefersPointerLocked: Bool {
        pointerLockRequested
    }

    private func applyNeedsPointerLockUpdate() {
        PointerLockSwizzle.installIfNeeded(for: view.window?.rootViewController)
        PointerLockSwizzle.installIfNeeded(for: self)
        setNeedsUpdateOfPrefersPointerLocked()
        var current: UIViewController? = parent
        while let vc = current {
            vc.setNeedsUpdateOfPrefersPointerLocked()
            current = vc.parent
        }
        view.window?.rootViewController?.setNeedsUpdateOfPrefersPointerLocked()
    }

    func refreshPointerLock() {
        applyNeedsPointerLockUpdate()
        DispatchQueue.main.async { [weak self] in
            self?.applyNeedsPointerLockUpdate()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
            self?.videoView.syncPointerLockState()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) { [weak self] in
            self?.videoView.syncPointerLockState()
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !forwardingPresses && !videoView.isFirstResponder {
            forwardingPresses = true
            defer { forwardingPresses = false }
            videoView.pressesBegan(presses, with: event)
            return
        }
        super.pressesBegan(presses, with: event)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !forwardingPresses && !videoView.isFirstResponder {
            forwardingPresses = true
            defer { forwardingPresses = false }
            videoView.pressesEnded(presses, with: event)
            return
        }
        super.pressesEnded(presses, with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !forwardingPresses && !videoView.isFirstResponder {
            forwardingPresses = true
            defer { forwardingPresses = false }
            videoView.pressesCancelled(presses, with: event)
            return
        }
        super.pressesCancelled(presses, with: event)
    }
}

struct RemoteSurface: UIViewControllerRepresentable {
    let session: ViewerSession
    let renderer: VideoRenderer
    let panning: Bool
    var trackpadMode = false
    var relativeMouseMode = false
    var pointerLockRequested = false
    let controlsHidden: Bool
    let zoom: Double
    let keyboardFocusRequest: UInt64?
    var keyboardResignRequest: UInt64? = nil
    let isKeyboardFocusCurrent: (UInt64) -> Bool
    let canApplyKeyboardFocus: () -> Bool
    var canAutoFocusHardwareKeyboard: () -> Bool = { true }
    var onHardwareKeyboardChanged: ((Bool) -> Void)? = nil
    var onPointerLockChanged: ((Bool) -> Void)? = nil
    #if DEBUG
    var setAVCheckControlsHidden: ((Bool) -> Void)? = nil
    var performAVFocusCheckAction: ((AVFocusCheckAction) -> Void)? = nil

    func onAVCheckControlsHidden(_ action: @escaping (Bool) -> Void) -> Self {
        var surface = self
        surface.setAVCheckControlsHidden = action
        return surface
    }

    func onAVFocusCheckAction(_ action: @escaping (AVFocusCheckAction) -> Void) -> Self {
        var surface = self
        surface.performAVFocusCheckAction = action
        return surface
    }
    #endif

    func makeUIViewController(context: Context) -> RemoteSurfaceViewController {
        RemoteSurfaceViewController(session: session, renderer: renderer)
    }

    func updateUIViewController(_ controller: RemoteSurfaceViewController, context: Context) {
        let view = controller.videoView
        #if DEBUG
        view.setAVCheckControlsHidden = setAVCheckControlsHidden
        view.performAVFocusCheckAction = performAVFocusCheckAction
        #endif
        view.onPointerLockChanged = onPointerLockChanged
        view.updateControls(panning: panning, trackpadMode: trackpadMode,
                            relativeMouseMode: relativeMouseMode,
                            controlsHidden: controlsHidden, zoom: zoom)
        view.isKeyboardFocusCurrent = isKeyboardFocusCurrent
        view.canApplyKeyboardFocus = canApplyKeyboardFocus
        view.canAutoFocusHardwareKeyboard = canAutoFocusHardwareKeyboard
        view.onHardwareKeyboardChanged = onHardwareKeyboardChanged
        view.resignKeyboardFocus(keyboardResignRequest)
        view.requestKeyboardFocus(keyboardFocusRequest)
        controller.pointerLockRequested = pointerLockRequested
        view.invalidatePointerStyleIfNeeded()
        view.syncPointerLockState()
    }
}

/// Tracks one trackpad or mouse button from its physical press to release.
/// It begins on the press and never fails on movement, unlike tap and pan.
final class PointerButtonGestureRecognizer: UIGestureRecognizer {
    /// Wire button for the active press: 0 primary, 1 secondary.
    private(set) var pressedButton: Int?
    private var trackedTouch: UITouch?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard trackedTouch == nil, touches.count == 1, let touch = touches.first,
              touch.type == .indirectPointer else {
            if trackedTouch == nil { state = .failed }
            return
        }
        let mask = event.buttonMask
        let middle = UIEvent.ButtonMask(rawValue: 1 << 2)
        if mask.contains(.secondary) && !mask.contains(.primary) && !mask.contains(middle) {
            pressedButton = 1
        } else if mask.contains(middle) && !mask.contains(.primary) && !mask.contains(.secondary) {
            pressedButton = 2
        } else if mask.isEmpty || mask.contains(.primary) {
            pressedButton = 0
        } else {
            // Other buttons have no wire mapping on iPad; leave them unhandled.
            state = .failed
            return
        }
        trackedTouch = touch
        state = .began
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let trackedTouch, touches.contains(trackedTouch) else { return }
        state = .changed
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let trackedTouch, touches.contains(trackedTouch) else { return }
        state = .ended
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let trackedTouch, touches.contains(trackedTouch) else { return }
        state = .cancelled
    }

    override func reset() {
        super.reset()
        trackedTouch = nil
        pressedButton = nil
    }
}

// BEGIN GCScrollNormalizer
struct GCScrollAxisNormalizer {
    private var sawZero = true
    private var lastNonZeroAt: CFTimeInterval = 0
    private var lastNotchAt: CFTimeInterval = 0
    private var accum: Double = 0
    private var lastSign: Int = 0

    mutating func reset() {
        sawZero = true
        lastNonZeroAt = 0
        lastNotchAt = 0
        accum = 0
        lastSign = 0
    }

    mutating func process(_ value: Float, at now: CFTimeInterval) -> Double {
        if value == 0 {
            sawZero = true
            accum = 0
            return 0
        }
        let v = Double(value)
        guard v.isFinite else { return 0 }
        let sign = v > 0 ? 1 : -1
        let dt = lastNonZeroAt > 0 ? max(0, now - lastNonZeroAt) : 1.0
        lastNonZeroAt = now
        if sign != lastSign {
            accum = 0
            sawZero = true
            lastNotchAt = 0
            lastSign = sign
        }
        let mag = abs(v)
        if sawZero || dt > 0.070 {
            sawZero = false
            accum = 0
            lastNotchAt = now
            return Double(sign) * 10.0
        }
        accum += mag
        let sinceNotch = lastNotchAt > 0 ? max(0, now - lastNotchAt) : 1.0
        if sinceNotch >= 0.045 && accum >= 20.0 {
            accum = 0
            lastNotchAt = now
            return Double(sign) * 10.0
        }
        if sinceNotch >= 0.050 && mag >= 0.5 && mag <= 5.0 {
            accum = 0
            lastNotchAt = now
            return Double(sign) * 10.0
        }
        return 0
    }

    static func scaleDiscretePanDelta(_ raw: CGFloat) -> Double {
        let v = Double(raw)
        guard v.isFinite, v != 0 else { return 0 }
        let notches = min(6.0, max(1.0, (abs(v) / 5.0).rounded()))
        return (v > 0 ? 10.0 : -10.0) * notches
    }
}
// END GCScrollNormalizer

final class RemoteVideoView: MTKView, UIGestureRecognizerDelegate, UIPointerInteractionDelegate {
    private weak var session: ViewerSession?
    private var drag: (button: Int, point: CGPoint)?
    /// A trackpad or mouse button held since its physical press, bound to the
    /// session's input-release generation so a release never reaches a replacement.
    private var pointerPress: (button: Int, point: CGPoint, epoch: UInt64)?
    private var scrollAnchors: [ObjectIdentifier: CGPoint] = [:]
    private var heldKeys: [UIKeyboardHIDUsage: UInt16] = [:]
    private var gcHeldUsages: [Int: (code: UInt16, downAt: CFTimeInterval)] = [:]
    private var gcKeyboardHooked = false
    private var lastReportedFirstResponder = false
    private var backspaceRepeat = PhysicalBackspaceRepeat()
    private var backspaceRepeatTimer: Timer?
    private var backspaceRepeatEpoch: UInt64?

    private var panning = false
    private var trackpadMode = false
    private var relativeMouseMode = false
    private var pointerLockActive = false
    private var pointerInteraction: UIPointerInteraction?
    private var lastHiddenPointerStyle = false
    private var isHoveringVideo = false
    private var lastGCMouseMoveAt: CFTimeInterval = 0
    private var continuousRelMovedX: Double = 0
    private var continuousRelMovedY: Double = 0
    private var continuousRelSentX: Double = 0
    private var continuousRelSentY: Double = 0
    private var lastRelativeHoverLocation: CGPoint?
    private var lastRelativePressLocation: CGPoint?
    private var gcHeldButtons: Set<Int> = []
    private let gcDeltaLock = NSLock()
    private var gcPendingDX: Double = 0
    private var gcPendingDY: Double = 0
    private var gcDrainScheduled = false
    private var gcScrollNormX = GCScrollAxisNormalizer()
    private var gcScrollNormY = GCScrollAxisNormalizer()
    private var gcPendingScrollDX: Double = 0
    private var gcPendingScrollDY: Double = 0
    private var gcScrollDrainScheduled = false
    private var gcLastScrollEventAt: CFTimeInterval = 0
    private var diagGCScrollCount: Int = 0
    private var diagLastGCX: Float = 0
    private var diagLastGCY: Float = 0
    private var diagUIEventScrollCount: Int = 0
    private var diagUIDiscreteCount: Int = 0
    private var diagUIContinuousCount: Int = 0
    private var diagLastUIX: Double = 0
    private var diagLastUIY: Double = 0
    private var diagScrollSentCount: Int = 0
    private var diagLastGCMouseCount: Int = 0
    var onPointerLockChanged: ((Bool) -> Void)?
    var onRequestPointerLockRefresh: (() -> Void)?
    private var trackpadCursor = CGPoint(x: 0.5, y: 0.5)
    private var trackpadDrag: (point: CGPoint, lastLocation: CGPoint)?
    private var dragIsPencil = false
    private var tapIsPencil = false
    private var pinchActive = false
    private var controlsHidden = false
    private var zoom = 1.0
    private var localGestures: [UIGestureRecognizer] = []
    private var remoteGestures: [UIGestureRecognizer] = []
    private var dragGesture: UIPanGestureRecognizer?
    private var tapGesture: UITapGestureRecognizer?
    private var secondaryTapGesture: UITapGestureRecognizer?
    private var discreteScrollGesture: UIPanGestureRecognizer?
    private var continuousScrollGesture: UIPanGestureRecognizer?
    private var scrollingGesture: UIPanGestureRecognizer?
    private var threeFingerPanGesture: UIPanGestureRecognizer?
    private var trackpadDragGesture: UILongPressGestureRecognizer?
    private var pointerButtonGesture: PointerButtonGestureRecognizer?
    private var pinchZoomGesture: UIPinchGestureRecognizer?
    private var lastLayoutSize = CGSize.zero
    private var lastKeyboardFocusRequest: UInt64?
    private var lastKeyboardResignRequest: UInt64?
    private var pendingKeyboardFocusRequest: UInt64?
    private var initializedKeyboardFocus = false
    private var initializedKeyboardResign = false
    var isKeyboardFocusCurrent: ((UInt64) -> Bool)?
    var canApplyKeyboardFocus: (() -> Bool)?
    var canAutoFocusHardwareKeyboard: (() -> Bool)?
    var onHardwareKeyboardChanged: ((Bool) -> Void)?
    private var keyboardFocusAttempt: UInt64?
    private var keyboardFocusRetryDeadline: CFTimeInterval?
    private var avSurface: AVVideoSurface?
    #if DEBUG
    // For a frozen-frame functional check, enable EIGHTREMOTE_RENDERER_CHECK,
    // EIGHTREMOTE_DRAW_ON_ARRIVAL and EIGHTREMOTE_BACKGROUND_RENDER (all 1).
    // Caches/8Remote/renderer-check.json contains version 1 and only numeric fields.
    // Status: 1 running, 2 passed, 3 failed. Steps: 0 stable frame, 1 zoom/retry,
    // 2 pan, 3 Fit, 4 resize, 5 restore. Successful completion has mask 31 and
    // failureCode 0. Failure codes: 1 detached, 2 wrong render mode, 3 timeout,
    // 4 frame/session changed, 5 wrong transition, 6 invalid pointer geometry.
    private struct RendererCheck {
        let start: CFTimeInterval
        var deadline: CFTimeInterval
        var step = 0
        var completedMask = 0
        var stableSince: CFTimeInterval?
        var frozenFrameID: UInt64?
        var last: VideoRenderer.RendererCheckSnapshot?
        var requestedSize: CGSize?
        var originalDrawableSize: CGSize?
        var originalAutoResize: Bool?
    }

    private static var rendererCheckStarted = false
    private var rendererCheck: RendererCheck?
    private var rendererCheckTimer: Timer?
    private var rendererCheckLabel: UILabel?
    private var avCheck: AVGeometryCheck?
    private var avFocusCheck: AVFocusCheck?
    var performAVFocusCheckAction: ((AVFocusCheckAction) -> Void)?
    var setAVCheckControlsHidden: ((Bool) -> Void)?
    private static var didStartAVCheck = false
    #endif
    private var metalDisplayLink: CAMetalDisplayLink?
    private var pendingMetalDisplayTimer: DispatchSourceTimer?
    private var pendingMetalDisplayTimerToken: UUID?
    private var lastMetalTargetTimestamp: CFTimeInterval = 0

    deinit {
        pendingMetalDisplayTimer?.cancel()
        #if DEBUG
        pendingMetalDisplayDraw?.cancel()
        #endif
        metalDisplayLink?.invalidate()
    }
    #if DEBUG
    private var pendingMetalDisplayDraw: Task<Void, Never>?
    private struct MetalDeadlineUpdate {
        let token = UUID()
        let update: CAMetalDisplayLink.Update
        let callbackTime: CFTimeInterval
        let expiresAt: CFTimeInterval
        let generation: UUID
        let linkID: ObjectIdentifier
        let windowID: ObjectIdentifier
        let drawableSize: CGSize
        let boundsSize: CGSize
    }
    private var metalDeadlineUpdate: MetalDeadlineUpdate?
    private weak var metalDeadlineRenderer: VideoRenderer?
    #endif

    init(session: ViewerSession, renderer: VideoRenderer) {
        self.session = session
        super.init(frame: .zero, device: renderer.device)
        configureVideo(renderer)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardSceneWillDeactivate(_:)),
                                               name: UIScene.willDeactivateNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardAppWillDeactivate),
                                               name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardSceneDidActivate(_:)),
                                               name: UIScene.didActivateNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWindowDidBecomeKey(_:)),
                                               name: UIWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(pointerLockStateDidChange(_:)),
                                               name: UIPointerLockState.didChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(gcMouseDidConnect(_:)),
                                               name: .GCMouseDidConnect, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(gcMouseDidConnect(_:)),
                                               name: .GCMouseDidBecomeCurrent, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(gcMouseDidDisconnect(_:)),
                                               name: .GCMouseDidDisconnect, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(gcKeyboardDidConnect(_:)),
                                               name: .GCKeyboardDidConnect, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(gcKeyboardDidDisconnect(_:)),
                                               name: .GCKeyboardDidDisconnect, object: nil)

        // Finger touches keep tap-on-release and a drag threshold. Trackpad and
        // mouse buttons use the press recognizers below instead.
        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragPointer))
        drag.maximumNumberOfTouches = 1
        drag.allowedTouchTypes = Self.directAndPencilTouchTypes
        drag.delegate = self

        let scrolling = UIPanGestureRecognizer(target: self, action: #selector(scroll))
        scrolling.minimumNumberOfTouches = 2
        scrolling.maximumNumberOfTouches = 2
        scrolling.allowedTouchTypes = Self.directTouchTypes
        scrolling.delegate = self

        let threeFingerPan = UIPanGestureRecognizer(target: self, action: #selector(panImage))
        threeFingerPan.minimumNumberOfTouches = 3
        threeFingerPan.maximumNumberOfTouches = 3
        threeFingerPan.allowedTouchTypes = Self.directTouchTypes

        let discreteScroll = UIPanGestureRecognizer(target: self, action: #selector(scroll))
        discreteScroll.allowedScrollTypesMask = .discrete
        discreteScroll.delegate = self

        let continuousScroll = UIPanGestureRecognizer(target: self, action: #selector(scroll))
        continuousScroll.allowedScrollTypesMask = .continuous
        continuousScroll.delegate = self

        let tap = UITapGestureRecognizer(target: self, action: #selector(click))
        tap.require(toFail: drag)
        tap.allowedTouchTypes = Self.directAndPencilTouchTypes
        tap.delegate = self

        let secondaryTap = UITapGestureRecognizer(target: self, action: #selector(click))
        secondaryTap.numberOfTouchesRequired = 2
        secondaryTap.allowedTouchTypes = Self.directTouchTypes
        secondaryTap.require(toFail: scrolling)
        tap.require(toFail: secondaryTap)

        let trackpadDrag = UILongPressGestureRecognizer(target: self, action: #selector(trackpadHoldDrag))
        trackpadDrag.numberOfTapsRequired = 1
        trackpadDrag.minimumPressDuration = 0.05
        trackpadDrag.allowableMovement = 20
        trackpadDrag.allowedTouchTypes = Self.directTouchTypes
        trackpadDrag.isEnabled = false

        // A Mac receives mouse-down at the physical press, not at release, so a
        // trackpad or mouse press-drag-release maps directly to down, moves and up.
        let pointerButton = PointerButtonGestureRecognizer(target: self, action: #selector(pressPointer))
        pointerButton.delegate = self
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hover))
        dragGesture = drag
        tapGesture = tap
        secondaryTapGesture = secondaryTap
        scrollingGesture = scrolling
        discreteScrollGesture = discreteScroll
        continuousScrollGesture = continuousScroll
        threeFingerPanGesture = threeFingerPan
        trackpadDragGesture = trackpadDrag
        pointerButtonGesture = pointerButton
        remoteGestures = [drag, scrolling, threeFingerPan, discreteScroll, continuousScroll, tap, secondaryTap, pointerButton, hover]
        for gesture in remoteGestures { addGestureRecognizer(gesture) }
        addGestureRecognizer(trackpadDrag)

        let panImage = UIPanGestureRecognizer(target: self, action: #selector(panImage))
        panImage.maximumNumberOfTouches = 1
        panImage.allowedTouchTypes = Self.pointerTouchTypes
        localGestures = [panImage]
        for gesture in localGestures {
            gesture.isEnabled = false
            addGestureRecognizer(gesture)
        }

        let pinchImage = UIPinchGestureRecognizer(target: self, action: #selector(pinchImage))
        pinchImage.allowedTouchTypes = Self.directTouchTypes
        pinchImage.delegate = self
        pinchZoomGesture = pinchImage
        addGestureRecognizer(pinchImage)

        let interaction = UIPointerInteraction(delegate: self)
        addInteraction(interaction)
        self.pointerInteraction = interaction
    }

    private var shouldHideSystemPointer: Bool {
        !panning && session?.connected == true && (relativeMouseMode || session?.cursorModel.hostHidesCursor == true)
    }

    func invalidatePointerStyleIfNeeded() {
        let desired = shouldHideSystemPointer
        if desired != lastHiddenPointerStyle {
            lastHiddenPointerStyle = desired
            pointerInteraction?.invalidate()
        }
    }

    func pointerInteraction(_ interaction: UIPointerInteraction,
                            regionFor request: UIPointerRegionRequest,
                            defaultRegion: UIPointerRegion) -> UIPointerRegion? {
        defaultRegion
    }

    func pointerInteraction(_ interaction: UIPointerInteraction,
                            styleFor region: UIPointerRegion) -> UIPointerStyle? {
        shouldHideSystemPointer ? UIPointerStyle.hidden() : nil
    }

    func updateControls(panning: Bool, trackpadMode: Bool, relativeMouseMode: Bool, controlsHidden: Bool, zoom: Double) {
        if self.panning != panning && panning {
            clearPendingKeyboardFocus()
        }
        let otherChanged = self.panning != panning || self.trackpadMode != trackpadMode
            || self.controlsHidden != controlsHidden || (!panning && self.zoom != zoom)
        if otherChanged {
            releaseInput()
        } else if self.relativeMouseMode != relativeMouseMode {
            drag = nil
            pointerPress = nil
            lastRelativeHoverLocation = nil
            lastRelativePressLocation = nil
            gcDeltaLock.lock()
            gcPendingDX = 0
            gcPendingDY = 0
            gcDrainScheduled = false
            gcScrollNormX.reset()
            gcScrollNormY.reset()
            gcPendingScrollDX = 0
            gcPendingScrollDY = 0
            gcScrollDrainScheduled = false
            gcDeltaLock.unlock()
            continuousRelMovedX = 0
            continuousRelMovedY = 0
            continuousRelSentX = 0
            continuousRelSentY = 0
            releaseGCHeldButtons()
        }
        let enteredRelative = !self.relativeMouseMode && relativeMouseMode
        self.controlsHidden = controlsHidden
        self.zoom = zoom
        self.trackpadMode = trackpadMode
        self.relativeMouseMode = relativeMouseMode
        avSurface?.layout(in: bounds)
        if VideoRenderer.usesAVRenderer, !VideoRenderer.allowsAVInput {
            self.panning = panning
            invalidatePointerStyleIfNeeded()
            updateGCMouseHandlers()
            updateGCKeyboardHandler()
            return
        }
        trackpadDragGesture?.isEnabled = !panning && trackpadMode && !relativeMouseMode
        pinchZoomGesture?.isEnabled = true
        if self.panning != panning {
            self.panning = panning
            for gesture in remoteGestures { gesture.isEnabled = !panning }
            for gesture in localGestures { gesture.isEnabled = panning }
        }
        invalidatePointerStyleIfNeeded()
        if enteredRelative {
            ensureFirstResponder()
            pointerInteraction?.invalidate()
            onRequestPointerLockRefresh?()
        }
        updateGCMouseHandlers()
        updateGCKeyboardHandler()
    }

    func syncPointerLockState() {
        let locked = window?.windowScene?.pointerLockState?.isLocked == true
        applyPointerLockState(locked)
    }

    private func applyPointerLockState(_ locked: Bool) {
        if pointerLockActive != locked {
            pointerLockActive = locked
            onPointerLockChanged?(locked)
        }
        pointerInteraction?.invalidate()
        updateGCMouseHandlers()
        if locked {
            reclaimHardwareKeyboardIfEligible()
            updateGCKeyboardHandler()
        }
    }

    @objc private func pointerLockStateDidChange(_ notification: Notification) {
        guard let scene = notification.userInfo?[UIPointerLockState.sceneUserInfoKey] as? UIScene,
              scene === window?.windowScene else { return }
        let locked = scene.pointerLockState?.isLocked == true
        DispatchQueue.main.async { [weak self] in
            self?.applyPointerLockState(locked)
        }
    }

    @objc private func gcMouseDidConnect(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.updateGCMouseHandlers() }
    }

    @objc private func gcMouseDidDisconnect(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.releaseGCHeldButtons()
            self.updateGCMouseHandlers()
        }
    }

    private func updateGCMouseHandlers() {
        let moveActive = relativeMouseMode && !panning && window != nil && session?.connected == true
        let lockedActive = moveActive && pointerLockActive
        var mice: [GCMouse] = []
        var seenMice: Set<ObjectIdentifier> = []
        for mouse in GCMouse.mice() {
            if seenMice.insert(ObjectIdentifier(mouse)).inserted { mice.append(mouse) }
        }
        if let current = GCMouse.current, seenMice.insert(ObjectIdentifier(current)).inserted {
            mice.append(current)
        }
        let mouseCountChanged = diagLastGCMouseCount != mice.count
        diagLastGCMouseCount = mice.count
        if !moveActive {
            for mouse in mice {
                mouse.mouseInput?.mouseMovedHandler = nil
                mouse.mouseInput?.leftButton.pressedChangedHandler = nil
                mouse.mouseInput?.rightButton?.pressedChangedHandler = nil
                mouse.mouseInput?.middleButton?.pressedChangedHandler = nil
                mouse.mouseInput?.scroll.valueChangedHandler = nil
            }
            gcDeltaLock.lock()
            gcPendingDX = 0
            gcPendingDY = 0
            gcDrainScheduled = false
            gcScrollNormX.reset()
            gcScrollNormY.reset()
            gcPendingScrollDX = 0
            gcPendingScrollDY = 0
            gcScrollDrainScheduled = false
            gcLastScrollEventAt = 0
            gcDeltaLock.unlock()
            releaseGCHeldButtons()
            if mouseCountChanged {
                publishScrollDiagnostic()
            }
            return
        }
        if !lockedActive {
            gcDeltaLock.lock()
            gcScrollNormX.reset()
            gcScrollNormY.reset()
            gcPendingScrollDX = 0
            gcPendingScrollDY = 0
            gcScrollDrainScheduled = false
            gcLastScrollEventAt = 0
            gcDeltaLock.unlock()
        }
        for mouse in mice {
            guard let input = mouse.mouseInput else { continue }
            input.mouseMovedHandler = { [weak self] _, deltaX, deltaY in
                guard let self else { return }
                let schedule: Bool
                self.gcDeltaLock.lock()
                self.gcPendingDX += Double(deltaX)
                // GameController reports +Y up; Win32 SendInput relative mouse uses +Y down.
                self.gcPendingDY += Double(-deltaY)
                if !self.gcDrainScheduled {
                    self.gcDrainScheduled = true
                    schedule = true
                } else {
                    schedule = false
                }
                self.gcDeltaLock.unlock()
                if schedule {
                    DispatchQueue.main.async { [weak self] in self?.drainGCMouseDeltas() }
                }
            }
            if lockedActive {
                input.scroll.valueChangedHandler = { [weak self] _, xValue, yValue in
                    guard let self else { return }
                    let now = CACurrentMediaTime()
                    let schedule: Bool
                    self.gcDeltaLock.lock()
                    if xValue != 0 || yValue != 0 {
                        self.diagGCScrollCount += 1
                        self.diagLastGCX = xValue
                        self.diagLastGCY = yValue
                    }
                    // On iPadOS GameController, GCMouseInput.scroll reports vertical wheel movement on xValue
                    // and horizontal wheel movement on yValue.
                    let dx = self.gcScrollNormX.process(yValue, at: now)
                    let dy = self.gcScrollNormY.process(xValue, at: now)
                    if dx != 0 || dy != 0 {
                        self.gcPendingScrollDX += dx
                        self.gcPendingScrollDY += dy
                        if !self.gcScrollDrainScheduled {
                            self.gcScrollDrainScheduled = true
                            schedule = true
                        } else {
                            schedule = false
                        }
                    } else if xValue != 0 || yValue != 0 {
                        if !self.gcScrollDrainScheduled {
                            self.gcScrollDrainScheduled = true
                            schedule = true
                        } else {
                            schedule = false
                        }
                    } else {
                        schedule = false
                    }
                    self.gcDeltaLock.unlock()
                    if schedule {
                        DispatchQueue.main.async { [weak self] in self?.drainGCMouseScroll() }
                    }
                }
                input.leftButton.pressedChangedHandler = { [weak self] _, _, pressed in
                    DispatchQueue.main.async { self?.handleGCMouseButton(0, pressed: pressed) }
                }
                input.rightButton?.pressedChangedHandler = { [weak self] _, _, pressed in
                    DispatchQueue.main.async { self?.handleGCMouseButton(1, pressed: pressed) }
                }
                input.middleButton?.pressedChangedHandler = { [weak self] _, _, pressed in
                    DispatchQueue.main.async { self?.handleGCMouseButton(2, pressed: pressed) }
                }
            } else {
                input.scroll.valueChangedHandler = nil
                input.leftButton.pressedChangedHandler = nil
                input.rightButton?.pressedChangedHandler = nil
                input.middleButton?.pressedChangedHandler = nil
                releaseGCHeldButtons()
            }
        }
        if mice.count > 0 || mouseCountChanged {
            publishScrollDiagnostic()
        }
    }

    private func publishScrollDiagnostic() {
        gcDeltaLock.lock()
        let gcCnt = diagGCScrollCount
        let gcX = diagLastGCX
        let gcY = diagLastGCY
        gcDeltaLock.unlock()
        let summary = "mice \(diagLastGCMouseCount) · gc \(gcCnt) (\(String(format: "%.2f", gcX)),\(String(format: "%.2f", gcY))) · uiEv \(diagUIEventScrollCount) d:\(diagUIDiscreteCount) c:\(diagUIContinuousCount) (\(String(format: "%.1f", diagLastUIX)),\(String(format: "%.1f", diagLastUIY))) · sent \(diagScrollSentCount) · lock \(pointerLockActive ? 1 : 0)"
        session?.recordScrollDiagnostic(summary)
    }

    private func drainGCMouseScroll() {
        gcDeltaLock.lock()
        let dx = gcPendingScrollDX
        let dy = gcPendingScrollDY
        gcPendingScrollDX = 0
        gcPendingScrollDY = 0
        gcScrollDrainScheduled = false
        gcDeltaLock.unlock()
        guard relativeMouseMode, pointerLockActive, !panning, session?.connected == true,
              window != nil, !hasLocalTextResponder(),
              dx != 0 || dy != 0 else {
            publishScrollDiagnostic()
            return
        }
        gcDeltaLock.lock()
        gcLastScrollEventAt = CACurrentMediaTime()
        gcDeltaLock.unlock()
        if session?.relativeScroll(dx: dx, dy: dy, modifiers: currentHeldKeyboardModifierFlags()) == true {
            diagScrollSentCount += 1
        }
        publishScrollDiagnostic()
    }

    private func drainGCMouseDeltas() {
        gcDeltaLock.lock()
        let dx = gcPendingDX
        let dy = gcPendingDY
        gcPendingDX = 0
        gcPendingDY = 0
        gcDrainScheduled = false
        gcDeltaLock.unlock()
        guard relativeMouseMode, (pointerLockActive || isHoveringVideo), !panning, session?.connected == true,
              dx != 0 || dy != 0 else { return }
        lastGCMouseMoveAt = CACurrentMediaTime()
        session?.relativeMove(dx: dx, dy: dy, modifiers: currentHeldKeyboardModifierFlags())
    }

    private func handleGCMouseButton(_ button: Int, pressed: Bool) {
        guard relativeMouseMode, pointerLockActive, !panning, session?.connected == true else { return }
        if pressed {
            reclaimHardwareKeyboardIfEligible()
            guard gcHeldButtons.insert(button).inserted else { return }
            session?.relativeButton("down", button: button, modifiers: currentHeldKeyboardModifierFlags())
        } else {
            guard gcHeldButtons.remove(button) != nil else { return }
            session?.relativeButton("up", button: button, modifiers: currentHeldKeyboardModifierFlags())
        }
    }

    private func releaseGCHeldButtons() {
        guard !gcHeldButtons.isEmpty else { return }
        let buttons = gcHeldButtons
        gcHeldButtons.removeAll()
        let flags = currentHeldKeyboardModifierFlags()
        for button in buttons {
            session?.relativeButton("up", button: button, modifiers: flags)
        }
    }

    @objc private func gcKeyboardDidConnect(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.updateGCKeyboardHandler() }
    }

    @objc private func gcKeyboardDidDisconnect(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.releaseGCHeldKeys()
            self.updateGCKeyboardHandler()
        }
    }

    private func canDeliverGCKeyboardInput() -> Bool {
        #if DEBUG
        guard avFocusCheck == nil else { return false }
        #endif
        guard !panning,
              let window, window.isKeyWindow,
              window.windowScene?.activationState == .foregroundActive,
              window.rootViewController?.presentedViewController == nil,
              session?.connected == true,
              !VideoRenderer.usesAVRenderer || session?.renderer?.isAVInputReady == true,
              !hasLocalTextResponder(),
              canApplyKeyboardFocus?() == true,
              canAutoFocusHardwareKeyboard?() == true else { return false }
        return true
    }

    private func syncHardwareKeyboardIndicator() {
        let active = isFirstResponder || (gcKeyboardHooked && canDeliverGCKeyboardInput())
        guard active != lastReportedFirstResponder else { return }
        lastReportedFirstResponder = active
        DispatchQueue.main.async { [weak self] in
            self?.onHardwareKeyboardChanged?(active)
        }
    }

    private func updateGCKeyboardHandler() {
        let shouldHook = session?.connected == true && !panning && window != nil
        if shouldHook, let input = GCKeyboard.coalesced?.keyboardInput {
            input.keyChangedHandler = { [weak self] _, _, keyCode, pressed in
                let usage = Int(keyCode.rawValue)
                DispatchQueue.main.async { [weak self] in
                    self?.handleGCKey(usage: usage, pressed: pressed)
                }
            }
            gcKeyboardHooked = true
        } else {
            GCKeyboard.coalesced?.keyboardInput?.keyChangedHandler = nil
            gcKeyboardHooked = false
            releaseGCHeldKeys()
        }
        syncHardwareKeyboardIndicator()
    }

    private func handleGCKey(usage: Int, pressed: Bool) {
        guard let code = Self.macKeyCode(forHIDUsage: usage) else { return }
        if pressed {
            guard canDeliverGCKeyboardInput() else { return }
            if gcHeldUsages[usage] != nil { return }
            if let hid = UIKeyboardHIDUsage(rawValue: usage) {
                heldKeys.removeValue(forKey: hid)
            }
            if usage == 0x2a {
                let modFlags = currentHeldKeyboardModifierFlags()
                let plain = modFlags == 0 && heldKeys.isEmpty && gcHeldUsages.isEmpty
                guard backspaceRepeat.begin(at: CACurrentMediaTime(), plain: plain) else { return }
                guard session?.key(code, down: true, modifiers: modFlags, physicalBackspace: true) == true else {
                    stopBackspaceRepeat(release: false)
                    return
                }
                gcHeldUsages[usage] = (code, CACurrentMediaTime())
                backspaceRepeatEpoch = session?.inputReleaseGeneration
                scheduleBackspaceRepeat()
                return
            } else {
                stopBackspaceRepeat(release: false)
            }
            let modFlags = currentHeldKeyboardModifierFlags(includingUsage: usage)
            if session?.key(code, down: true, modifiers: modFlags) == true {
                gcHeldUsages[usage] = (code, CACurrentMediaTime())
            }
        } else {
            guard let held = gcHeldUsages.removeValue(forKey: usage) else { return }
            if usage == 0x2a { stopBackspaceRepeat(release: true) }
            var modFlags = currentHeldKeyboardModifierFlags()
            if let own = Self.modifierFlag(forHIDUsage: usage), own != .alphaShift, !hasHeldModifier(matching: own) {
                modFlags &= ~modifiers(own)
            }
            session?.key(held.code, down: false, modifiers: modFlags)
        }
    }

    private func releaseGCHeldKeys() {
        guard !gcHeldUsages.isEmpty else { return }
        let items = gcHeldUsages
        gcHeldUsages.removeAll()
        if items[0x2a] != nil { stopBackspaceRepeat(release: true) }
        for (usage, held) in items {
            var flags = currentHeldKeyboardModifierFlags()
            if let own = Self.modifierFlag(forHIDUsage: usage), own != .alphaShift, !hasHeldModifier(matching: own) {
                flags &= ~modifiers(own)
            }
            session?.key(held.code, down: false, modifiers: flags)
        }
    }

    private func currentHeldKeyboardModifierFlags(includingUsage extraUsage: Int? = nil) -> UInt64 {
        var flags: UIKeyModifierFlags = []
        func isDown(_ usage: Int) -> Bool {
            if extraUsage == usage { return true }
            if gcHeldUsages[usage] != nil { return true }
            if let hid = UIKeyboardHIDUsage(rawValue: usage), heldKeys[hid] != nil { return true }
            return false
        }
        if isDown(0xe1) || isDown(0xe5) { flags.insert(.shift) }
        if isDown(0xe0) || isDown(0xe4) { flags.insert(.control) }
        if isDown(0xe2) || isDown(0xe6) { flags.insert(.alternate) }
        if isDown(0xe3) || isDown(0xe7) { flags.insert(.command) }
        if isDown(0x39) { flags.insert(.alphaShift) }
        return modifiers(flags)
    }

    func requestKeyboardFocus(_ request: UInt64?) {
        let previousRequest = lastKeyboardFocusRequest
        lastKeyboardFocusRequest = request
        initializedKeyboardFocus = true
        guard let request else {
            clearPendingKeyboardFocus()
            return
        }
        guard !panning else { return }
        if previousRequest == request {
            if !isFirstResponder, pendingKeyboardFocusRequest == request {
                applyPendingKeyboardFocus()
            }
            return
        }
        clearPendingKeyboardFocus()
        pendingKeyboardFocusRequest = request
        applyPendingKeyboardFocus()
    }

    func resignKeyboardFocus(_ request: UInt64?) {
        let previousRequest = lastKeyboardResignRequest
        lastKeyboardResignRequest = request
        guard initializedKeyboardResign else {
            initializedKeyboardResign = true
            return
        }
        guard let request, previousRequest != request else { return }
        clearPendingKeyboardFocus()
        if isFirstResponder { _ = resignFirstResponder() }
    }

    private func clearPendingKeyboardFocus() {
        pendingKeyboardFocusRequest = nil
        keyboardFocusAttempt = nil
        keyboardFocusRetryDeadline = nil
    }

    private func applyPendingKeyboardFocus(after delay: CFTimeInterval = 0) {
        guard let request = pendingKeyboardFocusRequest, keyboardFocusAttempt != request else { return }
        guard isKeyboardFocusCurrent?(request) == true else {
            clearPendingKeyboardFocus()
            return
        }
        guard !panning, window != nil, session?.connected == true, canBecomeFirstResponder else { return }
        if keyboardFocusRetryDeadline == nil { keyboardFocusRetryDeadline = CACurrentMediaTime() + 1.0 }
        keyboardFocusAttempt = request
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.keyboardFocusAttempt == request,
                  self.pendingKeyboardFocusRequest == request else { return }
            self.keyboardFocusAttempt = nil
            guard self.isKeyboardFocusCurrent?(request) == true else {
                self.clearPendingKeyboardFocus()
                return
            }
            guard !self.panning, self.window != nil, self.session?.connected == true,
                  self.canBecomeFirstResponder else {
                self.keyboardFocusRetryDeadline = nil
                return
            }
            // SwiftUI can clear its focus intent before UIKit has finished
            // resigning the local editor. Keep the explicit token until the
            // responder transfer succeeds or this short wait expires.
            if self.canApplyKeyboardFocus?() == true, !self.hasLocalTextResponder(), self.becomeFirstResponder() {
                self.clearPendingKeyboardFocus()
            } else if CACurrentMediaTime() < (self.keyboardFocusRetryDeadline ?? 0) {
                self.applyPendingKeyboardFocus(after: 0.02)
            } else {
                self.clearPendingKeyboardFocus()
            }
        }
    }

    private func hasLocalTextResponder() -> Bool {
        func hasTextResponder(_ view: UIView) -> Bool {
            if view.isFirstResponder && (view is UITextField || view is UITextView) { return true }
            return view.subviews.contains(where: hasTextResponder)
        }
        return window.map(hasTextResponder) ?? false
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            clearPendingKeyboardFocus()
        } else {
            applyPendingKeyboardFocus()
            onRequestPointerLockRefresh?()
            syncPointerLockState()
        }
        updateGCKeyboardHandler()
        updateRefreshRate(window?.windowScene?.screen.maximumFramesPerSecond, session: session)
        if VideoRenderer.usesAVRenderer {
            updateAVSurface()
            return
        }
        #if DEBUG
        applyOpaqueRendering()
        #endif
        if VideoRenderer.drawsOnArrival {
            session?.renderer?.setArrivalView(self, attached: window != nil)
            session?.renderer?.updateBackgroundTarget(for: self)
        }
        updateMetalDisplayLink()
        #if DEBUG
        reportRenderConfiguration(to: session)
        if window == nil {
            finishRendererCheck(failure: 1)
        } else {
            startRendererCheck()
        }
        #endif
    }

    private func updateAVSurface() {
        let viewID = ObjectIdentifier(self)
        guard window != nil else {
            #if DEBUG
            finishAVCheck(failure: 5, sample: avSurface?.checkGeometry())
            finishAVFocusCheck(failure: 5)
            #endif
            session?.renderer?.setAVOutput(for: viewID, submit: nil)
            avSurface?.stop()
            avSurface = nil
            return
        }
        guard #available(iOS 17.4, *), avSurface == nil, let renderer = session?.renderer else { return }
        isPaused = true
        if !VideoRenderer.allowsAVInput {
            for gesture in remoteGestures + localGestures { gesture.isEnabled = false }
            trackpadDragGesture?.isEnabled = false
            pinchZoomGesture?.isEnabled = false
        }
        let experiment = AVVideoSurface(renderer: renderer, viewID: viewID) { [weak self] ready in
            if ready {
                self?.applyPendingKeyboardFocus()
                self?.reclaimHardwareKeyboardIfEligible()
            } else {
                self?.releaseInput()
            }
            self?.updateGCKeyboardHandler()
        }
        #if DEBUG
        if ViewerSession.scrollDisplayTraceEnabled || ViewerSession.typingDisplayTraceEnabled {
            experiment.onScrollDisplayObservation = { [weak session] pixels, time, generation in
                session?.observeScrollDisplay(pixels, at: time, generation: generation)
            }
            experiment.onScrollDisplayReport = { [weak session] generation, stopped in
                session?.writeScrollDisplayTrace(generation: generation, stopped: stopped)
            }
        }
        #endif
        avSurface = experiment
        experiment.attach(to: self)
        #if DEBUG
        if VideoRenderer.runsAVCheck {
            startAVCheck()
            experiment.onCheckTick = { [weak self] in self?.advanceAVCheck() }
        }
        #endif
        renderer.setAVOutput(for: viewID) { [weak experiment] pixels, generation, ordinal in
            experiment?.offer(pixels, generation: generation, ordinal: ordinal)
        }
    }

    #if DEBUG
    private struct AVGeometryCheck {
        let originalControlsHidden: Bool
        let started: CFTimeInterval
        var originalCanvas: CGSize?
        var hiddenControlsCanvas: CGSize?
        var deadline: CFTimeInterval
        var step = 0
        var mask = 0
        var held = false
        var stableSince: CFTimeInterval?
        var previous: AVVideoSurface.CheckGeometry?
        var maxCoordinateError = 0.0
    }

    private func startAVCheck() {
        guard VideoRenderer.runsAVCheck, !Self.didStartAVCheck else { return }
        Self.didStartAVCheck = true
        let now = CACurrentMediaTime()
        avCheck = AVGeometryCheck(originalControlsHidden: controlsHidden, started: now, deadline: now + 5)
        writeAVCheck(status: 1, failure: 0, sample: nil)
    }

    private func advanceAVCheck() {
        guard var check = avCheck, let avSurface, let renderer = session?.renderer else { return }
        let now = CACurrentMediaTime()
        let sample = avSurface.checkGeometry()
        guard now <= check.deadline, now - check.started <= 25 else {
            finishAVCheck(failure: 1, sample: sample)
            return
        }
        guard let sample else { return }
        if !check.held {
            avSurface.holdAVCheckFrame()
            check.held = true
            avCheck = check
            writeAVCheck(status: 1, failure: 0, sample: sample)
            return
        }

        if check.step == 0 {
            if check.previous?.ordinal != sample.ordinal {
                check.previous = sample
                check.stableSince = now
                avCheck = check
                return
            }
            guard now - (check.stableSince ?? now) >= 0.5 else { return }
        } else {
            guard let previous = check.previous, previous.ordinal == sample.ordinal,
                  previous.generation == sample.generation else {
                finishAVCheck(failure: 2, sample: sample)
                return
            }
            if check.step < 4 {
                guard sample.revision > previous.revision else { return }
            }
        }
        guard let error = avMappingError(sample, renderer: renderer), error <= 0.001 else {
            check.maxCoordinateError = avMappingError(sample, renderer: renderer) ?? 1
            avCheck = check
            finishAVCheck(failure: 3, sample: sample)
            return
        }
        check.maxCoordinateError = max(check.maxCoordinateError, error)
        switch check.step {
        case 0:
            guard sample.viewport == VideoViewport() else { finishAVCheck(failure: 4, sample: sample); return }
            check.originalCanvas = sample.canvas
        case 3:
            guard sample.viewport == VideoViewport() else { finishAVCheck(failure: 4, sample: sample); return }
        case 1:
            guard sample.viewport.zoom == 2 else { finishAVCheck(failure: 4, sample: sample); return }
        case 2:
            guard sample.viewport.zoom == 2, sample.viewport.center != check.previous?.viewport.center else {
                finishAVCheck(failure: 4, sample: sample)
                return
            }
        case 4:
            guard controlsHidden != check.originalControlsHidden else { return }
            // The controls overlay the video. Toggling it must preserve the mapping.
            guard sample.canvas == check.originalCanvas, sample.viewport == VideoViewport() else {
                finishAVCheck(failure: 4, sample: sample)
                return
            }
            check.hiddenControlsCanvas = sample.canvas
        case 5:
            guard controlsHidden == check.originalControlsHidden else { return }
            guard sample.canvas == check.originalCanvas, sample.viewport == VideoViewport() else {
                finishAVCheck(failure: 4, sample: sample)
                return
            }
        default:
            return
        }

        check.mask |= 1 << check.step
        check.previous = sample
        if check.step == 5 {
            avCheck = check
            finishAVCheck(failure: 0, sample: sample)
            return
        }
        check.step += 1
        check.deadline = now + 3
        avCheck = check
        switch check.step {
        case 1:
            _ = renderer.setZoom(2, anchor: CGPoint(x: 0.5, y: 0.5))
        case 2:
            renderer.pan(by: CGPoint(x: bounds.width * 0.15, y: bounds.height * 0.10), in: bounds.size)
        case 3:
            _ = renderer.setZoom(1, anchor: CGPoint(x: 0.5, y: 0.5))
        case 4:
            guard let setAVCheckControlsHidden else { finishAVCheck(failure: 4, sample: sample); return }
            setAVCheckControlsHidden(!check.originalControlsHidden)
        case 5:
            guard let setAVCheckControlsHidden else { finishAVCheck(failure: 4, sample: sample); return }
            setAVCheckControlsHidden(check.originalControlsHidden)
        default:
            break
        }
        avSurface.layout(in: bounds)
        writeAVCheck(status: 1, failure: 0, sample: sample)
    }

    private func avMappingError(_ sample: AVVideoSurface.CheckGeometry, renderer: VideoRenderer) -> Double? {
        let canvas = sample.canvas
        let image = sample.image
        let clipped = image.intersection(CGRect(origin: .zero, size: canvas))
        guard canvas == bounds.size, clipped.width > 2, clipped.height > 2,
              let expected = sample.viewport.imageRect(viewSize: canvas, remoteSize: sample.remote),
              abs(image.minX - expected.minX) <= 0.01, abs(image.minY - expected.minY) <= 0.01,
              abs(image.width - expected.width) <= 0.01, abs(image.height - expected.height) <= 0.01 else { return nil }
        let inside = clipped.insetBy(dx: 1, dy: 1)
        var maximumError = 0.0
        for x in [inside.minX, inside.midX, inside.maxX] {
            for y in [inside.minY, inside.midY, inside.maxY] {
                guard let mapped = renderer.normalized(CGPoint(x: x, y: y), in: canvas,
                                                       viewID: ObjectIdentifier(self)) else { return nil }
                maximumError = max(maximumError, abs(mapped.x - (x - image.minX) / image.width),
                                   abs(mapped.y - (y - image.minY) / image.height))
            }
        }
        if clipped.minX > 1 || clipped.minY > 1 {
            guard renderer.normalized(.zero, in: canvas, viewID: ObjectIdentifier(self)) == nil else { return nil }
        }
        return maximumError
    }

    private func finishAVCheck(failure: Int, sample: AVVideoSurface.CheckGeometry?) {
        guard let check = avCheck else { return }
        writeAVCheck(status: failure == 0 ? 2 : 3, failure: failure, sample: sample)
        avCheck = nil
        if check.step >= 4, let setAVCheckControlsHidden {
            let original = check.originalControlsHidden
            DispatchQueue.main.async { setAVCheckControlsHidden(original) }
        }
        _ = session?.renderer?.setZoom(1, anchor: CGPoint(x: 0.5, y: 0.5))
        avSurface?.layout(in: bounds)
        avSurface?.finishAVCheck()
        if failure == 0 { startAVFocusCheck() }
    }

    private struct AVFocusCheck {
        let started: CFTimeInterval
        let originalLocalFocus: Bool
        let originalRemoteFocus: Bool
        var deadline: CFTimeInterval
        var step = 0
        var completedMask = 0
        var guardUntil = 0.0
    }

    private func startAVFocusCheck() {
        guard ProcessInfo.processInfo.environment["EIGHTREMOTE_AV_FOCUS_CHECK"] == "1",
              let avSurface, let performAVFocusCheckAction else { return }
        let now = CACurrentMediaTime()
        avFocusCheck = AVFocusCheck(started: now, originalLocalFocus: hasLocalTextResponder(),
                                    originalRemoteFocus: isFirstResponder, deadline: now + 3)
        avSurface.showAVFocusCheck(in: self)
        if isFirstResponder { _ = resignFirstResponder() }
        avSurface.onCheckTick = { [weak self] in self?.advanceAVFocusCheck() }
        avSurface.blockFocusCheckMapping(true)
        performAVFocusCheckAction(.requestRemote)
        writeAVFocusCheck(status: 1, failure: 0)
    }

    private func advanceAVFocusCheck() {
        guard var check = avFocusCheck, let avSurface, let performAVFocusCheckAction else { return }
        let now = CACurrentMediaTime()
        guard now <= check.deadline, now - check.started <= 15 else {
            finishAVFocusCheck(failure: 1)
            return
        }
        let ready = session?.renderer?.isAVInputReady == true
        switch check.step {
        case 0:
            guard !ready, pendingKeyboardFocusRequest != nil, !isFirstResponder else { return }
            avSurface.blockFocusCheckMapping(false)
        case 1:
            guard ready, isFirstResponder, pendingKeyboardFocusRequest == nil else { return }
            _ = resignFirstResponder()
            avSurface.blockFocusCheckMapping(true)
            performAVFocusCheckAction(.requestRemote)
        case 2:
            guard !ready, pendingKeyboardFocusRequest != nil, !isFirstResponder else { return }
            performAVFocusCheckAction(.focusLocal)
        case 3:
            guard hasLocalTextResponder(), pendingKeyboardFocusRequest == nil, !isFirstResponder else { return }
            avSurface.blockFocusCheckMapping(false)
            check.guardUntil = now + 0.25
        case 4:
            if isFirstResponder {
                finishAVFocusCheck(failure: 2)
                return
            }
            guard ready, now >= check.guardUntil, hasLocalTextResponder() else { return }
            performAVFocusCheckAction(.requestRemote)
        case 5:
            guard ready, isFirstResponder, !hasLocalTextResponder(),
                  pendingKeyboardFocusRequest == nil else { return }
        default:
            return
        }
        check.completedMask |= 1 << check.step
        if check.step == 5 {
            avFocusCheck = check
            finishAVFocusCheck(failure: 0)
        } else {
            check.step += 1
            check.deadline = now + 3
            avFocusCheck = check
            writeAVFocusCheck(status: 1, failure: 0)
        }
    }

    private func finishAVFocusCheck(failure: Int) {
        guard let check = avFocusCheck else { return }
        writeAVFocusCheck(status: failure == 0 ? 2 : 3, failure: failure)
        avFocusCheck = nil
        clearPendingKeyboardFocus()
        avSurface?.blockFocusCheckMapping(false)
        avSurface?.finishAVCheck()
        guard window != nil else { return }
        if check.originalLocalFocus {
            performAVFocusCheckAction?(.focusLocal)
        } else if check.originalRemoteFocus {
            performAVFocusCheckAction?(.requestRemote)
        } else {
            performAVFocusCheckAction?(.clearLocal)
            if isFirstResponder { _ = resignFirstResponder() }
        }
    }

    private func writeAVFocusCheck(status: Int, failure: Int) {
        guard let check = avFocusCheck else { return }
        let report: [String: Int] = [
            "version": 1, "status": status, "failureCode": failure, "step": check.step,
            "completedMask": check.completedMask, "remoteResponder": isFirstResponder ? 1 : 0,
            "localTextResponder": hasLocalTextResponder() ? 1 : 0,
            "pendingRequest": pendingKeyboardFocusRequest == nil ? 0 : 1,
            "mappingReady": session?.renderer?.isAVInputReady == true ? 1 : 0
        ]
        do {
            let cache = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true)
            let directory = cache.appendingPathComponent("8Remote", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(report).write(to: directory.appendingPathComponent("av-focus-check.json"), options: .atomic)
        } catch {
            // A missing numeric report cannot be counted as a pass.
        }
    }

    private func writeAVCheck(status: Int, failure: Int, sample: AVVideoSurface.CheckGeometry?) {
        guard let check = avCheck else { return }
        let report: [String: Double] = [
            "version": 1, "status": Double(status), "failureCode": Double(failure), "step": Double(check.step),
            "completedMask": Double(check.mask), "heldFrame": check.held ? 1 : 0, "maxCoordinateError": check.maxCoordinateError,
            "canvasWidth": Double(sample?.canvas.width ?? 0), "canvasHeight": Double(sample?.canvas.height ?? 0),
            "layerWidth": Double(sample?.image.width ?? 0), "layerHeight": Double(sample?.image.height ?? 0),
            "layerX": Double(sample?.image.minX ?? 0), "layerY": Double(sample?.image.minY ?? 0),
            "observedOrdinal": sample.map { Double($0.ordinal) } ?? 0,
            "controlsHidden": controlsHidden ? 1 : 0,
            "baselineWidth": Double(check.originalCanvas?.width ?? 0),
            "baselineHeight": Double(check.originalCanvas?.height ?? 0),
            "hiddenControlsWidth": Double(check.hiddenControlsCanvas?.width ?? 0),
            "hiddenControlsHeight": Double(check.hiddenControlsCanvas?.height ?? 0)
        ]
        do {
            let cache = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true)
            let directory = cache.appendingPathComponent("8Remote", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(report).write(to: directory.appendingPathComponent("av-check.json"), options: .atomic)
        } catch {
            // Missing diagnostics cannot be counted as a pass.
        }
    }

    private func startRendererCheck() {
        guard ProcessInfo.processInfo.environment["EIGHTREMOTE_RENDERER_CHECK"] == "1",
              !Self.rendererCheckStarted else { return }
        Self.rendererCheckStarted = true
        let now = CACurrentMediaTime()
        rendererCheck = RendererCheck(start: now, deadline: now + 8)
        let label = UILabel()
        label.text = "8Remote frozen-frame renderer check"
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .white
        label.backgroundColor = .black
        label.isUserInteractionEnabled = false
        label.sizeToFit()
        label.frame.origin = CGPoint(x: 8, y: 8)
        addSubview(label)
        rendererCheckLabel = label
        guard VideoRenderer.drawsInBackground else {
            finishRendererCheck(failure: 2)
            return
        }
        writeRendererCheck(status: 1, failure: 0)
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.advanceRendererCheck() }
        }
        rendererCheckTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func advanceRendererCheck() {
        guard var check = rendererCheck else { return }
        let now = CACurrentMediaTime()
        guard now <= check.deadline, now - check.start <= 25 else {
            finishRendererCheck(failure: 3)
            return
        }
        guard let renderer = session?.renderer else { finishRendererCheck(failure: 1); return }
        let viewID = ObjectIdentifier(self)
        guard let current = renderer.rendererCheckSnapshot(for: viewID) else { return }

        if check.step == 0, check.frozenFrameID == nil {
            guard let frameID = renderer.holdRendererCheckFrame(for: viewID) else { return }
            check.frozenFrameID = frameID
            rendererCheck = check
            writeRendererCheck(status: 1, failure: 0)
            return
        }
        guard current.latestFrameID == current.presentedFrameID else { return }
        guard current.latestFrameID == check.frozenFrameID else {
            finishRendererCheck(failure: 4)
            return
        }

        if check.step == 0 {
            if check.last?.latestFrameID != current.latestFrameID || check.last?.generation != current.generation {
                check.last = current
                check.stableSince = now
                rendererCheck = check
                return
            }
            guard now - (check.stableSince ?? now) >= 0.5 else { return }
        } else {
            guard let previous = check.last, previous.generation == current.generation,
                  previous.presentedFrameID == current.presentedFrameID else {
                finishRendererCheck(failure: 4)
                return
            }
            guard current.presentationTime > previous.presentationTime else { return }
            switch check.step {
            case 1:
                guard current.viewport.zoom == 2, current.acquisitionFailures == previous.acquisitionFailures + 1,
                      current.retries > previous.retries else { finishRendererCheck(failure: 5); return }
            case 2:
                guard current.viewport.zoom == 2, current.viewport.center != previous.viewport.center else {
                    finishRendererCheck(failure: 5)
                    return
                }
            case 3:
                guard current.viewport == VideoViewport() else { finishRendererCheck(failure: 5); return }
            case 4, 5:
                guard current.canvas == check.requestedSize else { return }
            default:
                finishRendererCheck(failure: 5)
                return
            }
        }

        guard rendererCheckMapping(current, renderer: renderer) else { finishRendererCheck(failure: 6); return }
        if check.step > 0 { check.completedMask |= 1 << (check.step - 1) }
        check.last = current
        if check.step == 5 {
            rendererCheck = check
            finishRendererCheck(failure: 0)
            return
        }

        check.step += 1
        check.deadline = now + 3
        rendererCheck = check
        switch check.step {
        case 1:
            renderer.failNextRendererCheckAcquisition(for: viewID)
            _ = renderer.setZoom(2, anchor: CGPoint(x: 0.5, y: 0.5))
        case 2:
            renderer.pan(by: CGPoint(x: bounds.width * 0.15, y: bounds.height * 0.10), in: bounds.size)
        case 3:
            _ = renderer.setZoom(1, anchor: CGPoint(x: 0.5, y: 0.5))
        case 4:
            check.originalDrawableSize = drawableSize
            check.originalAutoResize = autoResizeDrawable
            autoResizeDrawable = false
            let width = (drawableSize.width * 0.75).rounded()
            let height = (drawableSize.height * 0.75).rounded()
            check.requestedSize = CGSize(width: width, height: height)
            rendererCheck = check
            drawableSize = CGSize(width: width, height: height)
            renderer.updateBackgroundTarget(for: self)
        case 5:
            check.requestedSize = check.originalDrawableSize
            rendererCheck = check
            if let size = check.originalDrawableSize { drawableSize = size }
            renderer.updateBackgroundTarget(for: self)
        default:
            break
        }
        writeRendererCheck(status: 1, failure: 0)
    }

    private func rendererCheckMapping(_ current: VideoRenderer.RendererCheckSnapshot, renderer: VideoRenderer) -> Bool {
        guard bounds.width > 0, bounds.height > 0,
              let image = current.viewport.imageRect(viewSize: current.canvas, remoteSize: current.remote) else { return false }
        let clipped = image.intersection(CGRect(origin: .zero, size: current.canvas))
        guard clipped.width > 2, clipped.height > 2 else { return false }
        let inside = clipped.insetBy(dx: 1, dy: 1)
        for canvasPoint in [CGPoint(x: inside.midX, y: inside.midY), CGPoint(x: inside.minX, y: inside.minY),
                            CGPoint(x: inside.maxX, y: inside.maxY), CGPoint(x: inside.minX, y: inside.maxY),
                            CGPoint(x: inside.maxX, y: inside.minY)] {
            let point = CGPoint(x: canvasPoint.x * bounds.width / current.canvas.width,
                                y: canvasPoint.y * bounds.height / current.canvas.height)
            guard let mapped = renderer.normalized(point, in: bounds.size, viewID: ObjectIdentifier(self)),
                  abs(mapped.x - (canvasPoint.x - image.minX) / image.width) < 0.001,
                  abs(mapped.y - (canvasPoint.y - image.minY) / image.height) < 0.001 else { return false }
        }
        return true
    }

    private func finishRendererCheck(failure: Int) {
        guard let check = rendererCheck else { return }
        rendererCheckTimer?.invalidate()
        rendererCheckTimer = nil
        rendererCheckLabel?.removeFromSuperview()
        rendererCheckLabel = nil
        writeRendererCheck(status: failure == 0 ? 2 : 3, failure: failure)
        if let renderer = session?.renderer {
            renderer.endRendererCheck(for: ObjectIdentifier(self))
            _ = renderer.setZoom(1, anchor: CGPoint(x: 0.5, y: 0.5))
            if let size = check.originalDrawableSize { drawableSize = size }
            if let autoResize = check.originalAutoResize { autoResizeDrawable = autoResize }
            renderer.updateBackgroundTarget(for: self)
        }
        rendererCheck = nil
    }

    private func writeRendererCheck(status: Int, failure: Int) {
        guard let check = rendererCheck else { return }
        let observed = session?.renderer?.rendererCheckSnapshot(for: ObjectIdentifier(self))
        let layerSize = (layer as? CAMetalLayer)?.drawableSize
        func dimension(_ value: CGFloat?) -> Int {
            guard let value, value.isFinite, (0...65_536).contains(value) else { return 0 }
            return Int(value.rounded())
        }
        let report: [String: Int] = [
            "version": 1, "status": status, "step": check.step, "completedMask": check.completedMask,
            "failureCode": failure, "frozenFrame": check.frozenFrameID == nil ? 0 : 1,
            "acquisitionFailures": check.last?.acquisitionFailures ?? 0,
            "acquisitionRetries": observed?.retries ?? check.last?.retries ?? 0,
            "requestedWidth": dimension(check.requestedSize?.width), "requestedHeight": dimension(check.requestedSize?.height),
            "viewDrawableWidth": dimension(drawableSize.width), "viewDrawableHeight": dimension(drawableSize.height),
            "layerDrawableWidth": dimension(layerSize?.width), "layerDrawableHeight": dimension(layerSize?.height),
            "observedWidth": dimension(observed?.canvas.width), "observedHeight": dimension(observed?.canvas.height)
        ]
        do {
            let cache = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true)
            let directory = cache.appendingPathComponent("8Remote", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(report).write(to: directory.appendingPathComponent("renderer-check.json"),
                                                    options: .atomic)
        } catch {
            // Absence of the numeric report means the check could not be verified.
        }
    }

    private func clearMetalDeadlineUpdate() {
        metalDeadlineRenderer?.setMetalDeadlineWake(for: self, wake: nil)
        pendingMetalDisplayDraw?.cancel()
        pendingMetalDisplayDraw = nil
        metalDeadlineUpdate = nil
    }

    private func fillMetalDeadlineUpdate(expiring: Bool) {
        guard let pending = metalDeadlineUpdate else { return }
        guard let renderer = metalDeadlineRenderer, renderer === session?.renderer,
              let window, ObjectIdentifier(window) == pending.windowID,
              let link = metalDisplayLink, ObjectIdentifier(link) == pending.linkID,
              CACurrentMediaTime() < pending.expiresAt,
              renderer.metalDeadlineGeneration == pending.generation,
              drawableSize == pending.drawableSize, bounds.size == pending.boundsSize,
              CACurrentMediaTime() < pending.update.targetTimestamp - VideoRenderer.metalDeadlineRenderMargin else {
            clearMetalDeadlineUpdate()
            return
        }
        let committed = renderer.draw(in: self, update: pending.update,
                                      callbackTime: pending.callbackTime, filledAfterCallback: true)
        if committed || expiring { clearMetalDeadlineUpdate() }
    }

    private func armMetalDeadlineUpdate(_ update: CAMetalDisplayLink.Update,
                                        callbackTime: CFTimeInterval, renderer: VideoRenderer) {
        clearMetalDeadlineUpdate()
        guard let window, let link = metalDisplayLink else { return }
        // Retain only this refresh's borrowed drawable. The absolute expiry never
        // carries an unused opportunity into another requested refresh interval.
        let remaining = update.targetTimestamp - VideoRenderer.metalDeadlineRenderMargin - callbackTime
        let delay = min(remaining, 1.0 / Double(max(1, preferredFramesPerSecond)))
        guard delay > 0 else { return }
        let pending = MetalDeadlineUpdate(update: update, callbackTime: callbackTime,
                                          expiresAt: callbackTime + delay,
                                          generation: renderer.metalDeadlineGeneration,
                                          linkID: ObjectIdentifier(link), windowID: ObjectIdentifier(window), drawableSize: drawableSize,
                                          boundsSize: bounds.size)
        metalDeadlineUpdate = pending
        renderer.setMetalDeadlineWake(for: self) { [weak self] in
            self?.fillMetalDeadlineUpdate(expiring: false)
        }
        let deadline = ContinuousClock.now + .nanoseconds(Int64(delay * 1_000_000_000))
        pendingMetalDisplayDraw = Task { @MainActor [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled, let self,
                  self.metalDeadlineUpdate?.token == pending.token else { return }
            self.fillMetalDeadlineUpdate(expiring: true)
        }
    }
    #endif

    private func updateMetalDisplayLink() {
        guard !VideoRenderer.usesAVRenderer, VideoRenderer.usesMetalDisplayLink, !VideoRenderer.drawsOnArrival else { return }
        guard window != nil, let metalLayer = layer as? CAMetalLayer else {
            #if DEBUG
            clearMetalDeadlineUpdate()
            metalDeadlineRenderer?.setMetalDeadlineWake(for: self, wake: nil)
            metalDeadlineRenderer = nil
            #endif
            metalDisplayLink?.invalidate()
            metalDisplayLink = nil
            pendingMetalDisplayTimer?.cancel()
            pendingMetalDisplayTimer = nil
            pendingMetalDisplayTimerToken = nil
            return
        }
        #if DEBUG
        if VideoRenderer.usesMetalDeadlineFill {
            let renderer = session?.renderer
            if metalDeadlineRenderer !== renderer {
                clearMetalDeadlineUpdate()
                metalDeadlineRenderer?.setMetalDeadlineWake(for: self, wake: nil)
                metalDeadlineRenderer = renderer
            }
            if let pending = metalDeadlineUpdate,
               pending.drawableSize != drawableSize || pending.boundsSize != bounds.size {
                clearMetalDeadlineUpdate()
            }
        }
        #endif
        let refreshRate = Float(preferredFramesPerSecond)
        let displayLink: CAMetalDisplayLink
        if let existing = metalDisplayLink {
            displayLink = existing
        } else {
            isPaused = true
            displayLink = CAMetalDisplayLink(metalLayer: metalLayer)
            displayLink.delegate = self
            displayLink.preferredFrameLatency = 1
            displayLink.add(to: .main, forMode: .common)
            metalDisplayLink = displayLink
        }
        let range = CAFrameRateRange(minimum: refreshRate, maximum: refreshRate, preferred: refreshRate)
        if displayLink.preferredFrameRateRange != range {
            displayLink.preferredFrameRateRange = range
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateRefreshRate(window?.windowScene?.screen.maximumFramesPerSecond, session: session)
        #if DEBUG
        applyOpaqueRendering()
        #endif
        updateMetalDisplayLink()
        session?.renderer?.updateBackgroundTarget(for: self)
        #if DEBUG
        reportRenderConfiguration(to: session)
        #endif
        avSurface?.layout(in: bounds)
        let previousSize = lastLayoutSize
        lastLayoutSize = bounds.size
        guard previousSize != .zero, previousSize != lastLayoutSize, !panning else { return }
        if drag != nil || !scrollAnchors.isEmpty || !heldKeys.isEmpty { releaseInput() }
        // Reset in-progress recognizers so later updates cannot use an old anchor.
        for gesture in remoteGestures {
            gesture.isEnabled = false
            gesture.isEnabled = true
        }
        if trackpadMode {
            trackpadDragGesture?.isEnabled = false
            trackpadDragGesture?.isEnabled = true
        }
        pinchZoomGesture?.isEnabled = false
        pinchZoomGesture?.isEnabled = true
    }

    @objc private func panImage(_ recognizer: UIPanGestureRecognizer) {
        guard recognizer.state == .began || recognizer.state == .changed || recognizer.state == .ended else { return }
        session?.renderer?.pan(by: recognizer.translation(in: self), in: bounds.size)
        session?.notifyViewportChanged()
        avSurface?.layout(in: bounds)
        recognizer.setTranslation(.zero, in: self)
    }

    @objc private func pinchImage(_ recognizer: UIPinchGestureRecognizer) {
        switch recognizer.state {
        case .began:
            pinchActive = false
        case .changed:
            guard let session, bounds.width > 0, bounds.height > 0 else { return }
            if panning || pinchActive || abs(recognizer.scale - 1.0) > 0.04 {
                if !pinchActive {
                    pinchActive = true
                    if let scroll = scrollingGesture, scroll.state == .began || scroll.state == .changed {
                        scroll.isEnabled = false
                        scroll.isEnabled = true
                    }
                }
                let point = recognizer.location(in: self)
                session.setZoom(
                    session.zoom * Double(recognizer.scale),
                    anchor: CGPoint(x: point.x / bounds.width, y: point.y / bounds.height)
                )
                avSurface?.layout(in: bounds)
                recognizer.scale = 1
            }
        case .ended, .cancelled, .failed:
            pinchActive = false
        default:
            break
        }
    }

    required init(coder: NSCoder) { fatalError("Use init(session:renderer:)") }
    override var canBecomeFirstResponder: Bool {
        !VideoRenderer.usesAVRenderer || session?.renderer?.isAVInputReady == true
    }

    override var canBecomeFocused: Bool {
        !panning && session?.connected == true && canBecomeFirstResponder
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if isFirstResponder { return false }
        return super.canPerformAction(action, withSender: sender)
    }

    private static let pointerTouchTypes = [UITouch.TouchType.direct, .indirectPointer].map {
        NSNumber(value: $0.rawValue)
    }
    private static let directAndPencilTouchTypes = [UITouch.TouchType.direct, .pencil].map {
        NSNumber(value: $0.rawValue)
    }
    private static let directTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]

    // USB HID usages identify physical keys. The remote Mac applies its keyboard layout.
    // Virtual key codes match HIToolbox/Events.h.
    private static let macKeyCodes: [Int: UInt16] = [
        0x04: 0, 0x05: 11, 0x06: 8, 0x07: 2, 0x08: 14, 0x09: 3, 0x0a: 5,
        0x0b: 4, 0x0c: 34, 0x0d: 38, 0x0e: 40, 0x0f: 37, 0x10: 46, 0x11: 45,
        0x12: 31, 0x13: 35, 0x14: 12, 0x15: 15, 0x16: 1, 0x17: 17, 0x18: 32,
        0x19: 9, 0x1a: 13, 0x1b: 7, 0x1c: 16, 0x1d: 6,
        0x1e: 18, 0x1f: 19, 0x20: 20, 0x21: 21, 0x22: 23, 0x23: 22,
        0x24: 26, 0x25: 28, 0x26: 25, 0x27: 29,
        0x28: 36, 0x29: 53, 0x2a: 51, 0x2b: 48, 0x2c: 49,
        0x2d: 27, 0x2e: 24, 0x2f: 33, 0x30: 30, 0x31: 42, 0x32: 42,
        0x33: 41, 0x34: 39, 0x35: 50, 0x36: 43, 0x37: 47, 0x38: 44, 0x39: 57,
        // F1–F12
        0x3a: 122, 0x3b: 120, 0x3c: 99, 0x3d: 118, 0x3e: 96, 0x3f: 97,
        0x40: 98, 0x41: 100, 0x42: 101, 0x43: 109, 0x44: 103, 0x45: 111,
        // Insert uses the Mac Help position. Forward Delete is distinct from Backspace.
        0x49: 114, 0x4a: 115, 0x4b: 116, 0x4c: 117, 0x4d: 119, 0x4e: 121,
        0x4f: 124, 0x50: 123, 0x51: 125, 0x52: 126,
        // Keypad Clear, operators, Enter, digits, decimal point and Equal.
        0x53: 71, 0x54: 75, 0x55: 67, 0x56: 78, 0x57: 69, 0x58: 76,
        0x59: 83, 0x5a: 84, 0x5b: 85, 0x5c: 86, 0x5d: 87, 0x5e: 88,
        0x5f: 89, 0x60: 91, 0x61: 92, 0x62: 82, 0x63: 65, 0x67: 81,
        0x64: 10, // ISO key next to left Shift
        // F13–F20 and Help
        0x68: 105, 0x69: 107, 0x6a: 113, 0x6b: 106, 0x6c: 64, 0x6d: 79,
        0x6e: 80, 0x6f: 90, 0x75: 114,
        // Left and right Control, Shift, Option and Command.
        0xe0: 59, 0xe1: 56, 0xe2: 58, 0xe3: 55,
        0xe4: 62, 0xe5: 60, 0xe6: 61, 0xe7: 54
    ]

    static func macKeyCode(forHIDUsage usage: Int) -> UInt16? {
        macKeyCodes[usage]
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if VideoRenderer.usesAVRenderer, session?.renderer?.isAVInputReady != true {
            super.pressesBegan(presses, with: event)
            return
        }
        guard !panning, session?.connected == true else {
            super.pressesBegan(presses, with: event)
            return
        }
        let supported = presses.filter { press in
            guard let key = press.key else { return false }
            return Self.macKeyCode(forHIDUsage: key.keyCode.rawValue) != nil
        }
        // Send modifier transitions before a key delivered in the same batch.
        for press in supported.sorted(by: { isModifier($0) && !isModifier($1) }) {
            guard let key = press.key, let code = Self.macKeyCode(forHIDUsage: key.keyCode.rawValue) else { continue }
            let usage = key.keyCode.rawValue
            if let gc = gcHeldUsages[usage] {
                if relativeMouseMode || isModifier(press) || usage == 0x2a || CACurrentMediaTime() - gc.downAt < 0.25 {
                    continue
                }
                // Non-game text repeat while GCKeyboard owns the physical hold: forward repeat keyDown
                // without inserting into heldKeys so release() never emits a duplicate keyUp.
                _ = session?.key(code, down: true, modifiers: modifiers(key.modifierFlags))
                continue
            }
            if usage == 0x2a {
                // UIKit can deliver duplicate/repeated pressesBegan callbacks.
                // Own Backspace cadence so those never multiply deletion.
                let plain = key.modifierFlags.intersection([.shift, .control, .alternate, .command]).isEmpty
                    && heldKeys.isEmpty
                guard backspaceRepeat.begin(at: CACurrentMediaTime(), plain: plain) else { continue }
                guard session?.key(code, down: true, modifiers: modifiers(key.modifierFlags),
                                   physicalBackspace: true) == true else {
                    stopBackspaceRepeat(release: false)
                    continue
                }
                heldKeys[key.keyCode] = code
                backspaceRepeatEpoch = session?.inputReleaseGeneration
                scheduleBackspaceRepeat()
                continue
            } else {
                // A chord added during a hold keeps its physical transitions,
                // but cannot turn into repeated destructive shortcuts.
                stopBackspaceRepeat(release: false)
            }
            if isModifier(press) {
                if heldKeys[key.keyCode] != nil { continue }
                var flags = key.modifierFlags
                if let own = Self.modifierFlag(forHIDUsage: key.keyCode.rawValue) { flags.insert(own) }
                if session?.key(code, down: true, modifiers: modifiers(flags)) == true {
                    heldKeys[key.keyCode] = code
                }
                continue
            }
            if session?.key(code, down: true, modifiers: modifiers(key.modifierFlags)) == true {
                heldKeys[key.keyCode] = code
            }
        }
        let remaining = presses.subtracting(supported)
        if !remaining.isEmpty { super.pressesBegan(remaining, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard !panning else {
            super.pressesEnded(presses, with: event)
            return
        }
        let remaining = release(presses)
        if !remaining.isEmpty { super.pressesEnded(remaining, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard !panning else {
            super.pressesCancelled(presses, with: event)
            return
        }
        let remaining = release(presses)
        if !remaining.isEmpty { super.pressesCancelled(remaining, with: event) }
    }

    private func ensureFirstResponder() {
        guard !isFirstResponder else { return }
        _ = becomeFirstResponder()
    }

    @discardableResult
    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        syncHardwareKeyboardIndicator()
        return became
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        releaseInput()
        syncHardwareKeyboardIndicator()
        return true
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        if let window, window !== newWindow {
            releaseInput()
            pointerLockActive = false
            updateGCMouseHandlers()
            GCKeyboard.coalesced?.keyboardInput?.keyChangedHandler = nil
            gcKeyboardHooked = false
        }
        super.willMove(toWindow: newWindow)
    }

    private func releaseInput() {
        stopBackspaceRepeat(release: true)
        heldKeys.removeAll()
        gcHeldUsages.removeAll()
        gcHeldButtons.removeAll()
        gcDeltaLock.lock()
        gcPendingDX = 0
        gcPendingDY = 0
        gcDrainScheduled = false
        gcScrollNormX.reset()
        gcScrollNormY.reset()
        gcPendingScrollDX = 0
        gcPendingScrollDY = 0
        gcScrollDrainScheduled = false
        gcLastScrollEventAt = 0
        diagGCScrollCount = 0
        diagLastGCX = 0
        diagLastGCY = 0
        gcDeltaLock.unlock()
        diagUIEventScrollCount = 0
        diagUIDiscreteCount = 0
        diagUIContinuousCount = 0
        diagLastUIX = 0
        diagLastUIY = 0
        diagScrollSentCount = 0
        diagLastGCMouseCount = 0
        isHoveringVideo = false
        continuousRelMovedX = 0
        continuousRelMovedY = 0
        continuousRelSentX = 0
        continuousRelSentY = 0
        lastRelativeHoverLocation = nil
        lastRelativePressLocation = nil
        drag = nil
        trackpadDrag = nil
        dragIsPencil = false
        tapIsPencil = false
        pinchActive = false
        pointerPress = nil
        scrollAnchors.removeAll()
        session?.releaseAll()
    }

    @objc private func keyboardSceneWillDeactivate(_ notification: Notification) {
        guard let scene = notification.object as? UIScene, scene === window?.windowScene else { return }
        releaseInput()
        updateGCKeyboardHandler()
    }

    @objc private func keyboardAppWillDeactivate() {
        releaseInput()
        updateGCKeyboardHandler()
    }

    @objc private func keyboardSceneDidActivate(_ notification: Notification) {
        guard let scene = notification.object as? UIScene, scene === window?.windowScene else { return }
        DispatchQueue.main.async { [weak self] in
            self?.reclaimHardwareKeyboardIfEligible()
            self?.updateGCKeyboardHandler()
            self?.onRequestPointerLockRefresh?()
            self?.syncPointerLockState()
        }
    }

    @objc private func keyboardWindowDidBecomeKey(_ notification: Notification) {
        guard let target = notification.object as? UIWindow, target === window else { return }
        DispatchQueue.main.async { [weak self] in
            self?.reclaimHardwareKeyboardIfEligible()
            self?.updateGCKeyboardHandler()
            self?.onRequestPointerLockRefresh?()
            self?.syncPointerLockState()
        }
    }

    private func reclaimHardwareKeyboardIfEligible() {
        #if DEBUG
        guard avFocusCheck == nil else { return }
        #endif
        guard !isFirstResponder, !panning,
              let window, window.isKeyWindow,
              window.windowScene?.activationState == .foregroundActive,
              window.rootViewController?.presentedViewController == nil,
              session?.connected == true,
              canBecomeFirstResponder,
              !hasLocalTextResponder(),
              canApplyKeyboardFocus?() == true,
              canAutoFocusHardwareKeyboard?() == true else { return }
        _ = becomeFirstResponder()
    }

    private func stopBackspaceRepeat(release: Bool) {
        backspaceRepeatTimer?.invalidate()
        backspaceRepeatTimer = nil
        if release { backspaceRepeat.cancel() } else { backspaceRepeat.suppress() }
        backspaceRepeatEpoch = nil
    }

    private func scheduleBackspaceRepeat() {
        guard let deadline = backspaceRepeat.deadline else { return }
        backspaceRepeatTimer?.invalidate()
        let timer = Timer(timeInterval: max(0.001, deadline - CACurrentMediaTime()), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.backspaceTimerFired() }
        }
        timer.tolerance = 0.002
        backspaceRepeatTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func backspaceTimerFired() {
        backspaceRepeatTimer = nil
        // A prior session already released its inputs. Never enqueue a
        // releaseAll (or a later key-up) into the replacement session.
        guard backspaceRepeatEpoch == session?.inputReleaseGeneration else {
            stopBackspaceRepeat(release: true)
            heldKeys.removeAll()
            drag = nil
            pointerPress = nil
            scrollAnchors.removeAll()
            return
        }
        guard window != nil, (isFirstResponder || gcHeldUsages[0x2a] != nil), !hasLocalTextResponder(), !panning,
              window?.windowScene?.activationState == .foregroundActive,
              session?.connected == true,
              !VideoRenderer.usesAVRenderer || session?.renderer?.isAVInputReady == true else {
            releaseInput()
            return
        }
        if backspaceRepeat.tick(at: CACurrentMediaTime()) {
            session?.repeatKey(51, modifiers: 0)
        }
        scheduleBackspaceRepeat()
    }

    private func release(_ presses: Set<UIPress>) -> Set<UIPress> {
        var remaining = presses
        for press in presses.sorted(by: { !isModifier($0) && isModifier($1) }) {
            guard let key = press.key, Self.macKeyCode(forHIDUsage: key.keyCode.rawValue) != nil else { continue }
            remaining.remove(press)
            let usage = key.keyCode.rawValue
            if gcHeldUsages[usage] != nil { continue }
            if usage == 0x2a { stopBackspaceRepeat(release: true) }
            if let code = heldKeys.removeValue(forKey: key.keyCode) {
                var flags = key.modifierFlags
                if let own = Self.modifierFlag(forHIDUsage: key.keyCode.rawValue),
                   own != .alphaShift, !hasHeldModifier(matching: own) {
                    flags.remove(own)
                }
                session?.key(code, down: false, modifiers: modifiers(flags))
            }
        }
        return remaining
    }

    private static func modifierFlag(forHIDUsage usage: Int) -> UIKeyModifierFlags? {
        switch usage {
        case 0xe0, 0xe4: return .control
        case 0xe1, 0xe5: return .shift
        case 0xe2, 0xe6: return .alternate
        case 0xe3, 0xe7: return .command
        case 0x39: return .alphaShift
        default: return nil
        }
    }

    private func hasHeldModifier(matching flag: UIKeyModifierFlags) -> Bool {
        switch flag {
        case .control: return heldKeys[.keyboardLeftControl] != nil || heldKeys[.keyboardRightControl] != nil || gcHeldUsages[0xe0] != nil || gcHeldUsages[0xe4] != nil
        case .shift: return heldKeys[.keyboardLeftShift] != nil || heldKeys[.keyboardRightShift] != nil || gcHeldUsages[0xe1] != nil || gcHeldUsages[0xe5] != nil
        case .alternate: return heldKeys[.keyboardLeftAlt] != nil || heldKeys[.keyboardRightAlt] != nil || gcHeldUsages[0xe2] != nil || gcHeldUsages[0xe6] != nil
        case .command: return heldKeys[.keyboardLeftGUI] != nil || heldKeys[.keyboardRightGUI] != nil || gcHeldUsages[0xe3] != nil || gcHeldUsages[0xe7] != nil
        default: return false
        }
    }

    private func isModifier(_ press: UIPress) -> Bool {
        guard let usage = press.key?.keyCode.rawValue else { return false }
        return usage == 0x39 || (0xe0...0xe7).contains(usage)
    }

    private func modifiers(_ flags: UIKeyModifierFlags) -> UInt64 {
        let supported: UIKeyModifierFlags = [.alphaShift, .shift, .control, .alternate, .command, .numericPad]
        return UInt64(flags.intersection(supported).rawValue)
    }

    @objc private func hover(_ recognizer: UIHoverGestureRecognizer) {
        isHoveringVideo = (recognizer.state == .began || recognizer.state == .changed)
        if relativeMouseMode {
            if pointerLockActive {
                lastRelativeHoverLocation = nil
                return
            }
            let loc = recognizer.location(in: self)
            switch recognizer.state {
            case .began:
                lastRelativeHoverLocation = loc
                onRequestPointerLockRefresh?()
            case .changed:
                if let prev = lastRelativeHoverLocation {
                    let dx = loc.x - prev.x
                    let dy = loc.y - prev.y
                    lastRelativeHoverLocation = loc
                    if CACurrentMediaTime() - lastGCMouseMoveAt > 0.25 && (dx != 0 || dy != 0) {
                        let scale = max(1.0, (session?.videoDimensions?.width ?? bounds.width) / max(1.0, bounds.width))
                        session?.relativeMove(dx: Double(dx * scale), dy: Double(dy * scale), modifiers: modifiers(recognizer.modifierFlags))
                    }
                } else {
                    lastRelativeHoverLocation = loc
                }
            default:
                lastRelativeHoverLocation = nil
            }
            return
        }
        guard recognizer.state == .began || recognizer.state == .changed,
              drag == nil, pointerPress == nil,
              let point = normalized(recognizer.location(in: self), session: session) else { return }
        reclaimHardwareKeyboardIfEligible()
        trackpadCursor = point
        session?.pointer("move", at: point, modifiers: modifiers(recognizer.modifierFlags))
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive event: UIEvent) -> Bool {
        if gestureRecognizer === discreteScrollGesture || gestureRecognizer === continuousScrollGesture {
            if event.type == .scroll {
                if gestureRecognizer === discreteScrollGesture {
                    diagUIEventScrollCount += 1
                    publishScrollDiagnostic()
                }
                return true
            }
            return false
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === discreteScrollGesture || gestureRecognizer === continuousScrollGesture {
            return false
        }
        if gestureRecognizer === dragGesture {
            dragIsPencil = touch.type == .pencil
        } else if gestureRecognizer === tapGesture {
            tapIsPencil = touch.type == .pencil
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        if (gestureRecognizer === pinchZoomGesture && otherGestureRecognizer === scrollingGesture)
            || (gestureRecognizer === scrollingGesture && otherGestureRecognizer === pinchZoomGesture) {
            return true
        }
        let isScrollA = gestureRecognizer === discreteScrollGesture || gestureRecognizer === continuousScrollGesture
        let isScrollB = otherGestureRecognizer === discreteScrollGesture || otherGestureRecognizer === continuousScrollGesture
        if isScrollA || isScrollB {
            return !panning
        }
        return false
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard session?.connected == true else { return false }
        if gestureRecognizer === pinchZoomGesture {
            return !VideoRenderer.usesAVRenderer || session?.renderer?.isAVInputReady == true
        }
        if panning { return localGestures.contains(gestureRecognizer) }
        if gestureRecognizer === discreteScrollGesture || gestureRecognizer === continuousScrollGesture {
            return !VideoRenderer.usesAVRenderer || session?.renderer?.isAVInputReady == true
        }
        if gestureRecognizer === threeFingerPanGesture {
            return (session?.zoom ?? 1) > 1.001
        }
        if gestureRecognizer === trackpadDragGesture {
            return trackpadMode && !relativeMouseMode
        }
        if (trackpadMode || relativeMouseMode) && (gestureRecognizer === dragGesture || gestureRecognizer === tapGesture
                            || gestureRecognizer === secondaryTapGesture || gestureRecognizer === scrollingGesture) {
            return !VideoRenderer.usesAVRenderer || session?.renderer?.isAVInputReady == true
        }
        let point = gestureRecognizer.location(in: self)
        if let pan = gestureRecognizer as? UIPanGestureRecognizer, !pan.allowedTouchTypes.isEmpty {
            let translation = pan.translation(in: self)
            return normalized(CGPoint(x: point.x - translation.x, y: point.y - translation.y), session: session) != nil
        }
        return normalized(point, session: session) != nil
    }

    @objc private func click(_ recognizer: UITapGestureRecognizer) {
        let isPencil = recognizer === tapGesture && tapIsPencil
        tapIsPencil = false
        let button = recognizer.numberOfTouchesRequired == 2 || recognizer.buttonMaskRequired == .secondary ? 1 : 0
        let flags = modifiers(recognizer.modifierFlags)
        if relativeMouseMode {
            ensureFirstResponder()
            onRequestPointerLockRefresh?()
            session?.relativeButton("down", button: button, modifiers: flags)
            session?.relativeButton("up", button: button, modifiers: flags)
            return
        }
        let point: CGPoint
        if trackpadMode && !isPencil && recognizer.buttonMaskRequired != .secondary {
            point = trackpadCursor
        } else {
            guard let mapped = normalized(recognizer.location(in: self), session: session) else { return }
            point = mapped
            trackpadCursor = mapped
        }
        ensureFirstResponder()
        session?.pointer("down", at: point, button: button, modifiers: flags)
        session?.pointer("up", at: point, button: button, modifiers: flags)
    }

    @objc private func pressPointer(_ recognizer: PointerButtonGestureRecognizer) {
        if relativeMouseMode && pointerLockActive { return }
        let point = normalized(recognizer.location(in: self), session: session)
        let flags = modifiers(recognizer.modifierFlags)
        if relativeMouseMode {
            let loc = recognizer.location(in: self)
            switch recognizer.state {
            case .began:
                guard pointerPress == nil, let button = recognizer.pressedButton, let session else { return }
                ensureFirstResponder()
                onRequestPointerLockRefresh?()
                lastRelativePressLocation = loc
                pointerPress = (button, point ?? trackpadCursor, session.inputReleaseGeneration)
                session.relativeButton("down", button: button, modifiers: flags)
            case .changed:
                if let prev = lastRelativePressLocation {
                    let dx = loc.x - prev.x
                    let dy = loc.y - prev.y
                    lastRelativePressLocation = loc
                    if CACurrentMediaTime() - lastGCMouseMoveAt > 0.25 && (dx != 0 || dy != 0) {
                        let scale = max(1.0, (session?.videoDimensions?.width ?? bounds.width) / max(1.0, bounds.width))
                        session?.relativeMove(dx: Double(dx * scale), dy: Double(dy * scale), modifiers: flags)
                    }
                } else {
                    lastRelativePressLocation = loc
                }
            case .ended, .cancelled, .failed:
                lastRelativePressLocation = nil
                guard let press = pointerPress else { return }
                pointerPress = nil
                guard press.epoch == session?.inputReleaseGeneration else { return }
                session?.relativeButton("up", button: press.button, modifiers: flags)
            default:
                break
            }
            return
        }
        switch recognizer.state {
        case .began:
            guard pointerPress == nil, let button = recognizer.pressedButton, let point, let session else { return }
            ensureFirstResponder()
            trackpadCursor = point
            pointerPress = (button, point, session.inputReleaseGeneration)
            session.pointer("down", at: point, button: button, modifiers: flags)
        case .changed:
            guard let press = pointerPress else { return }
            guard press.epoch == session?.inputReleaseGeneration else {
                pointerPress = nil
                return
            }
            guard let point, point != press.point else { return }
            pointerPress?.point = point
            trackpadCursor = point
            session?.pointer("move", at: point, modifiers: flags)
        case .ended, .cancelled, .failed:
            guard let press = pointerPress else { return }
            pointerPress = nil
            // A releaseAll since the press already released this button remotely.
            guard press.epoch == session?.inputReleaseGeneration else { return }
            session?.pointer("up", at: point ?? press.point, button: press.button, modifiers: flags)
        default:
            break
        }
    }

    @objc private func trackpadHoldDrag(_ recognizer: UILongPressGestureRecognizer) {
        let flags = modifiers(recognizer.modifierFlags)
        switch recognizer.state {
        case .began:
            ensureFirstResponder()
            trackpadDrag = (trackpadCursor, recognizer.location(in: self))
            session?.pointer("down", at: trackpadCursor, button: 0, modifiers: flags)
        case .changed:
            guard var active = trackpadDrag else { return }
            let current = recognizer.location(in: self)
            let delta = CGPoint(x: current.x - active.lastLocation.x, y: current.y - active.lastLocation.y)
            active.lastLocation = current
            if delta != .zero {
                let next = TrackpadAcceleration.apply(delta: delta, viewSize: bounds.size, current: active.point)
                active.point = next
                trackpadCursor = next
                session?.pointer("move", at: next, modifiers: flags)
            }
            trackpadDrag = active
        case .ended, .cancelled, .failed:
            if let active = trackpadDrag {
                session?.pointer("up", at: active.point, button: 0, modifiers: flags)
            }
            trackpadDrag = nil
        default:
            break
        }
    }

    @objc private func dragPointer(_ recognizer: UIPanGestureRecognizer) {
        let flags = modifiers(recognizer.modifierFlags)
        if relativeMouseMode && !dragIsPencil {
            switch recognizer.state {
            case .began, .changed:
                if recognizer.state == .began {
                    ensureFirstResponder()
                    onRequestPointerLockRefresh?()
                }
                let delta = recognizer.translation(in: self)
                recognizer.setTranslation(.zero, in: self)
                if delta != .zero {
                    let speed = hypot(delta.x, delta.y)
                    let gain = min(2.4, max(0.85, 0.85 + speed * 0.045))
                    session?.relativeMove(dx: Double(delta.x * gain), dy: Double(delta.y * gain), modifiers: flags)
                }
            case .ended, .cancelled, .failed:
                dragIsPencil = false
            default:
                break
            }
            return
        }
        if trackpadMode && !dragIsPencil {
            switch recognizer.state {
            case .began:
                ensureFirstResponder()
                let delta = recognizer.translation(in: self)
                recognizer.setTranslation(.zero, in: self)
                if delta != .zero {
                    trackpadCursor = TrackpadAcceleration.apply(delta: delta, viewSize: bounds.size, current: trackpadCursor)
                    session?.pointer("move", at: trackpadCursor, modifiers: flags)
                }
            case .changed:
                let delta = recognizer.translation(in: self)
                recognizer.setTranslation(.zero, in: self)
                if delta != .zero {
                    trackpadCursor = TrackpadAcceleration.apply(delta: delta, viewSize: bounds.size, current: trackpadCursor)
                    session?.pointer("move", at: trackpadCursor, modifiers: flags)
                }
            case .ended, .cancelled, .failed:
                dragIsPencil = false
            default:
                break
            }
            return
        }
        let location = recognizer.location(in: self)
        let point = normalized(location, session: session)
        switch recognizer.state {
        case .began:
            let delta = recognizer.translation(in: self)
            let original = CGPoint(x: location.x - delta.x, y: location.y - delta.y)
            guard let start = normalized(original, session: session) else { return }
            ensureFirstResponder()
            let button = recognizer.buttonMask.contains(.secondary) ? 1 : 0
            let current = point ?? start
            trackpadCursor = current
            drag = (button, current)
            session?.pointer("down", at: start, button: button, modifiers: flags)
            if let point { session?.pointer("move", at: point, modifiers: flags) }
        case .changed:
            guard drag != nil, let point else { return }
            drag?.point = point
            trackpadCursor = point
            session?.pointer("move", at: point, modifiers: flags)
        case .ended, .cancelled, .failed:
            if let drag {
                session?.pointer("up", at: point ?? drag.point, button: drag.button, modifiers: flags)
            }
            drag = nil
            dragIsPencil = false
        default:
            break
        }
    }

    @objc private func scroll(_ recognizer: UIPanGestureRecognizer) {
        let isDiscrete = (recognizer === discreteScrollGesture)
        let isContinuous = (recognizer === continuousScrollGesture)
        let isPointerScroll = isDiscrete || isContinuous
        let now = CACurrentMediaTime()
        gcDeltaLock.lock()
        let lastGC = gcLastScrollEventAt
        gcDeltaLock.unlock()
        if isPointerScroll && lastGC > 0 && now - lastGC < 0.25 {
            recognizer.setTranslation(.zero, in: self)
            if isContinuous {
                continuousRelMovedX = 0
                continuousRelMovedY = 0
                continuousRelSentX = 0
                continuousRelSentY = 0
            }
            return
        }
        let mods = currentHeldKeyboardModifierFlags() | modifiers(recognizer.modifierFlags)
        let identifier = ObjectIdentifier(recognizer)
        if isDiscrete {
            switch recognizer.state {
            case .began:
                if !relativeMouseMode {
                    reclaimHardwareKeyboardIfEligible()
                    scrollAnchors[identifier] = normalized(recognizer.location(in: self), session: session) ?? trackpadCursor
                }
            case .changed, .ended:
                if !relativeMouseMode && scrollAnchors[identifier] == nil {
                    scrollAnchors[identifier] = normalized(recognizer.location(in: self), session: session) ?? trackpadCursor
                }
            default:
                scrollAnchors.removeValue(forKey: identifier)
                recognizer.setTranslation(.zero, in: self)
                return
            }
            let raw = recognizer.translation(in: self)
            recognizer.setTranslation(.zero, in: self)
            let sendX = GCScrollAxisNormalizer.scaleDiscretePanDelta(raw.x)
            let sendY = GCScrollAxisNormalizer.scaleDiscretePanDelta(raw.y)
            if raw != .zero {
                diagUIDiscreteCount += 1
                diagLastUIX = Double(raw.x)
                diagLastUIY = Double(raw.y)
            }
            if sendX != 0 || sendY != 0 {
                let sent: Bool
                if relativeMouseMode {
                    sent = session?.relativeScroll(dx: sendX, dy: sendY, modifiers: mods) == true
                } else if let scrollPoint = scrollAnchors[identifier] ?? Optional(trackpadCursor) {
                    sent = session?.scroll(dx: sendX, dy: sendY, at: scrollPoint, modifiers: mods) == true
                } else {
                    sent = false
                }
                if sent { diagScrollSentCount += 1 }
            }
            if raw != .zero {
                publishScrollDiagnostic()
            }
            if recognizer.state == .ended {
                scrollAnchors.removeValue(forKey: identifier)
            }
            return
        }
        if relativeMouseMode {
            let scale: Double = isContinuous ? 3.5 : 1.0
            switch recognizer.state {
            case .began:
                if isContinuous {
                    continuousRelMovedX = 0
                    continuousRelMovedY = 0
                    continuousRelSentX = 0
                    continuousRelSentY = 0
                }
                fallthrough
            case .changed, .ended:
                let delta = recognizer.translation(in: self)
                recognizer.setTranslation(.zero, in: self)
                if isContinuous && delta != .zero {
                    diagUIContinuousCount += 1
                    diagLastUIX = Double(delta.x)
                    diagLastUIY = Double(delta.y)
                }
                var sendX = Double(delta.x) * scale
                var sendY = Double(delta.y) * scale
                if isContinuous {
                    continuousRelMovedX += Double(delta.x)
                    continuousRelMovedY += Double(delta.y)
                    continuousRelSentX += sendX
                    continuousRelSentY += sendY
                    if recognizer.state == .ended {
                        if abs(continuousRelMovedY) >= 0.5 && abs(continuousRelSentY) < 10.0 {
                            sendY += (continuousRelMovedY > 0 ? 10.0 : -10.0) - continuousRelSentY
                        }
                        if abs(continuousRelMovedX) >= 0.5 && abs(continuousRelSentX) < 10.0 {
                            sendX += (continuousRelMovedX > 0 ? 10.0 : -10.0) - continuousRelSentX
                        }
                        continuousRelMovedX = 0
                        continuousRelMovedY = 0
                        continuousRelSentX = 0
                        continuousRelSentY = 0
                    }
                }
                if sendX != 0 || sendY != 0 {
                    if session?.relativeScroll(dx: sendX, dy: sendY, modifiers: mods) == true {
                        diagScrollSentCount += 1
                    }
                }
                if isContinuous && (delta != .zero || sendX != 0 || sendY != 0) {
                    publishScrollDiagnostic()
                }
            case .cancelled, .failed:
                if isContinuous {
                    continuousRelMovedX = 0
                    continuousRelMovedY = 0
                    continuousRelSentX = 0
                    continuousRelSentY = 0
                }
                recognizer.setTranslation(.zero, in: self)
            default:
                break
            }
            return
        }
        let scale: Double = isContinuous ? 3.5 : 1.0
        let delta = recognizer.translation(in: self)
        switch recognizer.state {
        case .began:
            if isContinuous {
                continuousRelMovedX = 0
                continuousRelMovedY = 0
                continuousRelSentX = 0
                continuousRelSentY = 0
            }
            reclaimHardwareKeyboardIfEligible()
            if trackpadMode && !isPointerScroll {
                scrollAnchors[identifier] = trackpadCursor
            } else {
                let point = recognizer.location(in: self)
                let origin = isPointerScroll ? point : CGPoint(x: point.x - delta.x, y: point.y - delta.y)
                scrollAnchors[identifier] = normalized(origin, session: session)
                    ?? (isContinuous ? trackpadCursor : nil)
            }
        case .changed, .ended:
            if isContinuous && scrollAnchors[identifier] == nil {
                scrollAnchors[identifier] = normalized(recognizer.location(in: self), session: session) ?? trackpadCursor
            }
        default:
            if isContinuous {
                continuousRelMovedX = 0
                continuousRelMovedY = 0
                continuousRelSentX = 0
                continuousRelSentY = 0
            }
            scrollAnchors.removeValue(forKey: identifier)
            recognizer.setTranslation(.zero, in: self)
            return
        }
        recognizer.setTranslation(.zero, in: self)
        if isContinuous && delta != .zero {
            diagUIContinuousCount += 1
            diagLastUIX = Double(delta.x)
            diagLastUIY = Double(delta.y)
        }
        var sendX = Double(delta.x) * scale
        var sendY = Double(delta.y) * scale
        if isContinuous {
            continuousRelMovedX += Double(delta.x)
            continuousRelMovedY += Double(delta.y)
            continuousRelSentX += sendX
            continuousRelSentY += sendY
            if recognizer.state == .ended {
                if abs(continuousRelMovedY) >= 0.5 && abs(continuousRelSentY) < 10.0 {
                    sendY += (continuousRelMovedY > 0 ? 10.0 : -10.0) - continuousRelSentY
                }
                if abs(continuousRelMovedX) >= 0.5 && abs(continuousRelSentX) < 10.0 {
                    sendX += (continuousRelMovedX > 0 ? 10.0 : -10.0) - continuousRelSentX
                }
                continuousRelMovedX = 0
                continuousRelMovedY = 0
                continuousRelSentX = 0
                continuousRelSentY = 0
            }
        }
        if let scrollPoint = scrollAnchors[identifier], sendX != 0 || sendY != 0 {
            if session?.scroll(dx: sendX, dy: sendY, at: scrollPoint, modifiers: mods) == true {
                if isPointerScroll { diagScrollSentCount += 1 }
            }
        }
        if isContinuous && (delta != .zero || sendX != 0 || sendY != 0) {
            publishScrollDiagnostic()
        }
        if recognizer.state == .ended { scrollAnchors.removeValue(forKey: identifier) }
    }
}

private final class AVVideoSurface: NSObject, @unchecked Sendable {
    private struct Input {
        let pixels: CVPixelBuffer
        let generation: UUID
        #if DEBUG
        let readyAt = CACurrentMediaTime()
        #endif
    }

    private struct Queued {
        let surfaceID: IOSurfaceID
        let pixels: CVPixelBuffer
        let ordinal: Int
        let fullFrameGeometry: CGSize
        #if DEBUG
        let queuedAt: CFTimeInterval
        let readyAt: CFTimeInterval
        #endif
    }

    #if DEBUG
    private static let diagnosticsEnabled = ProcessInfo.processInfo.environment["EIGHTREMOTE_DIAGNOSTICS"] == "1"
    private static let enqueueLog = OSLog(subsystem: "com.eightremote.viewer", category: .pointsOfInterest)
    private static let tracesEnqueue = ProcessInfo.processInfo.environment["EIGHTREMOTE_AV_TRACE"] == "1"
    private static let scheduledTiming = ProcessInfo.processInfo.environment["EIGHTREMOTE_AV_SCHEDULED"] == "1"
    private static let displayLinkPaced = !scheduledTiming
        && ProcessInfo.processInfo.environment["EIGHTREMOTE_AV_DISPLAY_LINK_PACED"] == "1"
    private static let displayLinkDelayMs = displayLinkPaced
        && ProcessInfo.processInfo.environment["EIGHTREMOTE_AV_DISPLAY_LINK_DELAY_MS"] == "8" ? 8 : 0
    private static let scheduledLeadMs: Int = {
        guard scheduledTiming else { return 0 }
        switch ProcessInfo.processInfo.environment["EIGHTREMOTE_AV_LEAD_MS"] {
        case "8": return 8
        case "16": return 16
        case "24": return 24
        default: return 0
        }
    }()
    // Camera calibration only. A second, read-only look at the displayed buffer this many
    // milliseconds after each display-link tick is logged beside the tick's own read, with the
    // tick's vsync time and every enqueue time. It never feeds input mapping or any decision.
    private static let secondReadDelayMs: Int = {
        guard diagnosticsEnabled else { return 0 }
        switch ProcessInfo.processInfo.environment["EIGHTREMOTE_AV_SECOND_READ"] {
        case "2": return 2
        case "4": return 4
        case "8": return 8
        default: return 0
        }
    }()
    private static let displayReadLimit = 7_200
    #endif
    private let container = CALayer()
    private let layer = AVSampleBufferDisplayLayer()
    private weak var renderer: VideoRenderer?
    private let viewID: ObjectIdentifier
    private let onMappingChanged: @MainActor (Bool) -> Void
    private var viewBounds = CGRect.zero
    private var observedGeometry: (generation: UUID, remote: CGSize)?
    #if DEBUG
    private var geometryRevision: UInt64 = 0
    private var holdUntil: CFTimeInterval?
    var onCheckTick: (@MainActor () -> Void)?
    var onScrollDisplayObservation: (@MainActor (CVPixelBuffer, UInt64, UUID) -> Void)?
    var onScrollDisplayReport: (@MainActor (UUID, Bool) -> Void)?
    private var focusCheckMappingBlocked = false
    #endif
    private var appliedViewport: VideoViewport?
    private var appliedBounds = CGRect.zero
    private var appliedImageRect = CGRect.zero
    private var tickIndex: UInt64 = 0
    private var settleAfterTick: UInt64 = 0
    private let lock = NSLock()
    private var pending: Input?
    private var firstOffer: (generation: UUID, time: CFTimeInterval)?
    private var lastOfferedOrdinal: UInt64 = 0
    private var accepting = true
    private var drainScheduled = false
    #if DEBUG
    private var replacements = 0
    #endif
    private var generation: UUID?
    private var displayLink: CADisplayLink?
    #if DEBUG
    private var label: UILabel?
    #endif
    private var queued: [Queued] = []
    private var format: CMVideoFormatDescription?
    private var lastObservedOrdinal = 0
    private var enqueued = 0
    private var fullFrameSize: CGSize?
    private var mappedOnce = false
    private var failureReported = false
    private var lastEnqueueTime: CFTimeInterval?
    private var panelRefreshInterval: CFTimeInterval = 1.0 / 60.0
    private var lastEnqueueClock: CFTimeInterval = 0
    #if DEBUG
    private let began = CACurrentMediaTime()
    private var lastSample = CACurrentMediaTime()
    private var lastObservedAt: CFTimeInterval?
    private var observations = 0
    private var nilObservations = 0
    private var unknownObservations = 0
    private var unbackedEnqueues = 0
    private var formatFailures = 0
    private var backedUpTicks = 0
    private var observationGaps = 0
    private var observationDelayMs = 0.0
    private var maximumObservationDelayMs = 0.0
    private var totalReadyToObservationMs = 0.0
    private var sampleCount = 0
    private var samples: [[String: Double]] = []
    private var metrics: [String: Double] = [:]
    private var metricsPending = false
    // Rows: tick, vsync ns, next vsync ns, first read ns, first ordinal, second read ns, second ordinal.
    // An ordinal is the enqueue count of the buffer the read returned; 0 means none or unknown.
    private var displayReads: [[UInt64]] = []
    // Rows: enqueue ordinal, decoded-and-ready ns, enqueue ns.
    private var displayEnqueues: [[UInt64]] = []
    private var omittedDisplayReads = 0
    private var omittedDisplayEnqueues = 0
    private var displayReadsChanged = false
    private var lastReadNs: UInt64 = 0
    private var lastReadOrdinal = 0
    private var secondReadTick: UInt64 = 0
    private var secondReadTimer: DispatchSourceTimer?
    #endif
    private var stopped = false

    init(renderer: VideoRenderer, viewID: ObjectIdentifier, onMappingChanged: @escaping @MainActor (Bool) -> Void) {
        self.renderer = renderer
        self.viewID = viewID
        self.onMappingChanged = onMappingChanged
        super.init()
    }

    private func isCurrent(_ generation: UUID) -> Bool {
        renderer?.isCurrentAVOutput(generation, viewID: viewID) == true
    }

    @MainActor
    @available(iOS 17.4, *)
    func attach(to view: UIView) {
        layer.videoGravity = .resizeAspect
        container.backgroundColor = UIColor.black.cgColor
        container.masksToBounds = true
        container.addSublayer(layer)
        view.layer.addSublayer(container)
        #if DEBUG
        if Self.diagnosticsEnabled || VideoRenderer.runsAVCheck {
            let text: String
            if VideoRenderer.runsAVCheck {
                text = "8Remote frozen-frame AV renderer check"
            } else {
                text = VideoRenderer.allowsAVInput
                    ? "8Remote AV renderer experiment · input enabled" : "8Remote AV renderer experiment · view only"
            }
            showLabel(text, in: view)
        }
        #endif
        layout(in: view.bounds)
        if let maxFPS = view.window?.windowScene?.screen.maximumFramesPerSecond, maxFPS >= 30 {
            lock.withLock { panelRefreshInterval = 1.0 / Double(maxFPS) }
        }
        let displayLink = CADisplayLink(target: self, selector: #selector(tick))
        displayLink.add(to: .main, forMode: .common)
        self.displayLink = displayLink
        #if DEBUG
        if Self.secondReadDelayMs > 0 {
            displayReads.reserveCapacity(Self.displayReadLimit)
            displayEnqueues.reserveCapacity(Self.displayReadLimit)
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
            timer.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.secondDisplayRead() }
            }
            timer.resume()
            secondReadTimer = timer
            displayReadsChanged = true
            writeDisplayReads()
        }
        writeReport()
        #endif
    }

    @MainActor
    func layout(in bounds: CGRect) {
        viewBounds = bounds
        let canvas = bounds.size
        var desiredViewport: VideoViewport?
        var child = CGRect(origin: .zero, size: canvas)
        if let observedGeometry, let viewport = renderer?.updateAVGeometry(
            viewID: viewID, generation: observedGeometry.generation, remote: observedGeometry.remote, canvas: canvas
        ), let image = viewport.imageRect(viewSize: canvas, remoteSize: observedGeometry.remote) {
            desiredViewport = viewport
            child = image
        }
        guard bounds != appliedBounds || child != appliedImageRect || desiredViewport != appliedViewport else { return }
        invalidateMapping()
        appliedViewport = desiredViewport
        appliedBounds = bounds
        appliedImageRect = child
        // A later display-link observation can reopen input. The transaction
        // applies geometry without animation; it supplies no scanout timestamp.
        settleAfterTick = tickIndex &+ 1
        #if DEBUG
        geometryRevision &+= 1
        #endif
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        container.frame = bounds
        layer.videoGravity = desiredViewport == nil ? .resizeAspect : .resize
        layer.frame = child
        CATransaction.commit()
    }

    @MainActor
    private func invalidateMapping() {
        guard let generation else { return }
        renderer?.setAVGeometryReady(nil, viewID: viewID, generation: generation)
        setMappingOpen(false)
    }

    private var mappingOpen = false

    @MainActor
    private func setMappingOpen(_ open: Bool) {
        guard mappingOpen != open else { return }
        mappingOpen = open
        onMappingChanged(open)
    }

    func offer(_ pixels: CVPixelBuffer, generation: UUID, ordinal: UInt64) {
        guard isCurrent(generation) else { return }
        let schedule = lock.withLock {
            guard accepting else { return false }
            if let firstOffer {
                // One attached surface belongs to one connection generation.
                guard firstOffer.generation == generation else { return false }
            } else {
                firstOffer = (generation, CACurrentMediaTime())
            }
            guard ordinal > lastOfferedOrdinal else { return false }
            lastOfferedOrdinal = ordinal
            #if DEBUG
            if pending != nil { replacements += 1 }
            #endif
            pending = Input(pixels: pixels, generation: generation)
            #if DEBUG
            // A display tick will drain only the newest decoded frame.
            guard !Self.displayLinkPaced else { return false }
            #endif
            guard !drainScheduled else { return false }
            let now = CACurrentMediaTime()
            guard now - lastEnqueueClock >= panelRefreshInterval * 0.72 else { return false }
            drainScheduled = true
            return true
        }
        if schedule {
            DispatchQueue.main.async { [weak self] in
                guard let self, #available(iOS 17.4, *) else { return }
                self.drain(self.layer.sampleBufferRenderer, consumesScheduledDrain: true)
            }
        }
    }

    @MainActor
    @available(iOS 17.4, *)
    private func drain(_ renderer: AVSampleBufferVideoRenderer, consumesScheduledDrain: Bool = false) {
        #if DEBUG
        if let holdUntil, CACurrentMediaTime() >= holdUntil { self.holdUntil = nil }
        let holding = holdUntil != nil
        #else
        let holding = false
        #endif
        if !stopped && !failureReported && !holding && !renderer.isReadyForMoreMediaData && lock.withLock({ pending != nil }) {
            renderer.flush()
        }
        let ready = !stopped && !failureReported && !holding && renderer.isReadyForMoreMediaData
        let input = lock.withLock {
            if consumesScheduledDrain { drainScheduled = false }
            guard ready else { return nil as Input? }
            let latest = pending
            pending = nil
            return latest
        }
        if let input, isCurrent(input.generation) { enqueue(input, into: renderer) }
        #if DEBUG
        if !ready, !holding, lock.withLock({ pending != nil }) { backedUpTicks += 1 }
        #endif
    }

    @MainActor
    @objc private func tick() {
        guard !stopped, !failureReported, #available(iOS 17.4, *) else { return }
        let videoRenderer = layer.sampleBufferRenderer
        let offer = lock.withLock { firstOffer }
        if generation == nil, let offer, isCurrent(offer.generation) { generation = offer.generation }
        if videoRenderer.status == .failed, generation != nil {
            reportFailure()
            return
        }
        if let link = displayLink, link.duration > 0.002 && link.duration < 0.05 {
            lock.withLock { panelRefreshInterval = link.duration }
            renderer?.recordDisplayVsync(targetTimestamp: link.targetTimestamp, duration: link.duration)
        }
        tickIndex &+= 1
        #if DEBUG
        lastReadNs = 0
        lastReadOrdinal = 0
        #endif
        let recognized = generation.map(isCurrent) == true && observe(videoRenderer)
        #if DEBUG
        let canOpenMapping = !focusCheckMappingBlocked
        #else
        let canOpenMapping = true
        #endif
        if VideoRenderer.allowsAVInput {
            if canOpenMapping, recognized, let observedGeometry, let appliedViewport, tickIndex >= settleAfterTick {
                renderer?.setAVGeometryReady(appliedViewport, viewID: viewID, generation: observedGeometry.generation)
                setMappingOpen(renderer?.isAVInputReady == true)
                if mappingOpen { mappedOnce = true }
            } else {
                invalidateMapping()
            }
        }
        #if DEBUG
        onCheckTick?()
        if Self.secondReadDelayMs > 0 { noteDisplayRead() }
        if Self.displayLinkDelayMs > 0 {
            let currentTick = tickIndex
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Self.displayLinkDelayMs)) { [weak self] in
                guard let self, self.tickIndex == currentTick, !self.stopped else { return }
                self.drain(videoRenderer)
            }
        } else {
            drain(videoRenderer)
        }
        #else
        drain(videoRenderer)
        #endif
        let now = CACurrentMediaTime()
        let waitingForInitialFrame = VideoRenderer.allowsAVInput ? !mappedOnce : lastObservedOrdinal == 0
        if waitingForInitialFrame, let offer, offer.generation == generation,
           now - offer.time >= 3 {
            reportFailure()
            return
        }
        #if DEBUG
        if Self.diagnosticsEnabled, now - lastSample >= 1 {
            sample(now)
            if sampleCount % 5 == 1 { loadMetrics(videoRenderer) }
        }
        #endif
    }

    @MainActor
    @available(iOS 17.4, *)
    private func observe(_ renderer: AVSampleBufferVideoRenderer) -> Bool {
        guard let pixels = renderer.displayedPixelBuffer() else {
            #if DEBUG
            nilObservations += 1
            #endif
            return false
        }
        #if DEBUG
        if Self.secondReadDelayMs > 0 { lastReadNs = DispatchTime.now().uptimeNanoseconds }
        #endif
        guard let surface = CVPixelBufferGetIOSurface(pixels),
              let match = queued.last(where: { $0.surfaceID == IOSurfaceGetID(surface.takeUnretainedValue()) }) else {
            #if DEBUG
            unknownObservations += 1
            #endif
            return false
        }
        #if DEBUG
        lastReadOrdinal = match.ordinal
        #endif
        if VideoRenderer.allowsAVInput, let generation {
            if observedGeometry?.remote != match.fullFrameGeometry || observedGeometry?.generation != generation {
                observedGeometry = (generation, match.fullFrameGeometry)
                layout(in: viewBounds)
            }
        } else if observedGeometry != nil {
            observedGeometry = nil
            layout(in: viewBounds)
        }
        guard match.ordinal > lastObservedOrdinal else { return true }
        lastObservedOrdinal = match.ordinal
        queued.removeAll { $0.ordinal < match.ordinal }
        #if DEBUG
        if let onScrollDisplayObservation, let generation {
            onScrollDisplayObservation(pixels, DispatchTime.now().uptimeNanoseconds, generation)
        }
        let now = CACurrentMediaTime()
        let age = max(0, (now - match.queuedAt) * 1_000)
        observations += 1
        observationDelayMs += age
        totalReadyToObservationMs += max(0, (now - match.readyAt) * 1_000)
        maximumObservationDelayMs = max(maximumObservationDelayMs, age)
        if let previous = lastObservedAt, now - previous > 0.025 { observationGaps += 1 }
        lastObservedAt = now
        #endif
        return true
    }

    @MainActor
    @available(iOS 17.4, *)
    private func enqueue(_ input: Input, into renderer: AVSampleBufferVideoRenderer) {
        if let generation, generation != input.generation {
            // A surface belongs to one connection. Ignore a later generation;
            // SwiftUI will attach a fresh experiment with the new surface.
            return
        }
        generation = input.generation
        let pixels = input.pixels
        if format == nil || format.map({ !CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: pixels) }) == true {
            var next: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: nil, imageBuffer: pixels, formatDescriptionOut: &next
            ) == noErr else { noteFormatFailure(); return }
            format = next
        }

        guard let format, let geometry = validatedFullFrame(format: format, pixels: pixels),
              fullFrameSize == nil || fullFrameSize == geometry else { noteFormatFailure(); return }
        fullFrameSize = geometry
        let now = CACurrentMediaTime()
        #if DEBUG
        let scheduledTiming = Self.scheduledTiming
        let desiredPTS = scheduledTiming ? input.readyAt + Double(Self.scheduledLeadMs) / 1_000 : now
        #else
        let scheduledTiming = false
        let desiredPTS = now
        #endif
        let pts = max(desiredPTS, (lastEnqueueTime ?? 0) + 0.000_001)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var result: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels, formatDescription: format,
                                                       sampleTiming: &timing, sampleBufferOut: &result) == noErr,
              let result else { noteFormatFailure(); return }
        if !scheduledTiming {
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(result, createIfNecessary: true),
                  CFArrayGetCount(attachments) == 1 else { noteFormatFailure(); return }
            let attachment = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(attachment, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        enqueued += 1
        lastEnqueueTime = pts
        lock.withLock { lastEnqueueClock = now }
        let surfaceID = CVPixelBufferGetIOSurface(pixels).map { IOSurfaceGetID($0.takeUnretainedValue()) }
        if let surfaceID {
            // Keep buffers alive while IDs are matchable. In diagnostics mode, remove
            // duplicate IDs so benchmark attribution never matches a reused surface.
            if queued.contains(where: { $0.surfaceID == surfaceID }) {
                queued.removeAll { $0.surfaceID == surfaceID }
                #if DEBUG
                if Self.diagnosticsEnabled {
                    unbackedEnqueues += 1
                } else {
                    while queued.count >= 4 { queued.removeFirst() }
                    queued.append(Queued(surfaceID: surfaceID, pixels: pixels, ordinal: enqueued, fullFrameGeometry: geometry,
                                         queuedAt: now, readyAt: input.readyAt))
                    if Self.secondReadDelayMs > 0 { noteDisplayEnqueue(readyAt: input.readyAt, queuedAt: now) }
                }
                #else
                while queued.count >= 4 { queued.removeFirst() }
                queued.append(Queued(surfaceID: surfaceID, pixels: pixels, ordinal: enqueued, fullFrameGeometry: geometry))
                #endif
            } else {
                #if DEBUG
                let limit = Self.diagnosticsEnabled ? 8 : 4
                while queued.count >= limit { queued.removeFirst() }
                queued.append(Queued(surfaceID: surfaceID, pixels: pixels, ordinal: enqueued, fullFrameGeometry: geometry,
                                     queuedAt: now, readyAt: input.readyAt))
                if Self.secondReadDelayMs > 0 { noteDisplayEnqueue(readyAt: input.readyAt, queuedAt: now) }
                #else
                while queued.count >= 4 { queued.removeFirst() }
                queued.append(Queued(surfaceID: surfaceID, pixels: pixels, ordinal: enqueued, fullFrameGeometry: geometry))
                #endif
            }
        } else {
            #if DEBUG
            unbackedEnqueues += 1
            #endif
        }
        #if DEBUG
        if Self.tracesEnqueue, Self.enqueueLog.signpostsEnabled, let surfaceID {
            let readyDelay = UInt64(max(0, (CACurrentMediaTime() - input.readyAt) * 1_000_000_000))
            os_signpost(.event, log: Self.enqueueLog, name: "AV Enqueue",
                        "ordinal=%{public}llu surfaceID=%{public}u readyToEnqueueNs=%{public}llu",
                        UInt64(enqueued), surfaceID, readyDelay)
        }
        #endif
        renderer.enqueue(result)
    }

    @MainActor
    private func validatedFullFrame(format: CMVideoFormatDescription, pixels: CVPixelBuffer) -> CGSize? {
        let size = CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
        guard size.width > 0, size.height > 0 else { return nil }
        let aperture = CMVideoFormatDescriptionGetCleanAperture(format, originIsAtTopLeft: true)
        guard aperture == CGRect(origin: .zero, size: size) else { return nil }
        if let ratio = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_PixelAspectRatio) {
            guard let spacing = ratio as? [String: NSNumber],
                  let horizontal = spacing[kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing as String]?.doubleValue,
                  let vertical = spacing[kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing as String]?.doubleValue,
                  horizontal.isFinite, horizontal > 0, horizontal == vertical else { return nil }
        }
        let display = CMVideoFormatDescriptionGetPresentationDimensions(
            format, usePixelAspectRatio: true, useCleanAperture: false
        )
        return display == size ? size : nil
    }

    @MainActor
    private func noteFormatFailure() {
        #if DEBUG
        formatFailures += 1
        #endif
        reportFailure()
    }

    @MainActor
    private func reportFailure() {
        guard !failureReported, let generation, isCurrent(generation) else { return }
        failureReported = true
        invalidateMapping()
        renderer?.reportAVFailure(generation: generation, viewID: viewID)
    }

    #if DEBUG
    private static func nanoseconds(_ time: CFTimeInterval?) -> UInt64 {
        guard let time, time.isFinite, time > 0 else { return 0 }
        return UInt64(time * 1_000_000_000)
    }

    @MainActor
    private func noteDisplayEnqueue(readyAt: CFTimeInterval, queuedAt: CFTimeInterval) {
        if displayEnqueues.count >= Self.displayReadLimit {
            displayEnqueues.removeFirst(Self.displayReadLimit / 6)
            omittedDisplayEnqueues += Self.displayReadLimit / 6
        }
        displayEnqueues.append([UInt64(enqueued), Self.nanoseconds(readyAt), Self.nanoseconds(queuedAt)])
        displayReadsChanged = true
    }

    @MainActor
    private func noteDisplayRead() {
        if displayReads.count >= Self.displayReadLimit {
            displayReads.removeFirst(Self.displayReadLimit / 6)
            omittedDisplayReads += Self.displayReadLimit / 6
        }
        displayReads.append([tickIndex, Self.nanoseconds(displayLink?.timestamp),
                             Self.nanoseconds(displayLink?.targetTimestamp),
                             lastReadNs, UInt64(max(0, lastReadOrdinal)), 0, 0])
        displayReadsChanged = true
        secondReadTick = tickIndex
        secondReadTimer?.schedule(deadline: .now() + .milliseconds(Self.secondReadDelayMs), leeway: .nanoseconds(0))
    }

    /// Looks at the displayed buffer again without touching what the tick's own read decided.
    @MainActor
    private func secondDisplayRead() {
        guard !stopped, #available(iOS 17.4, *), tickIndex == secondReadTick,
              let last = displayReads.indices.last, displayReads[last][0] == secondReadTick else { return }
        let pixels = layer.sampleBufferRenderer.displayedPixelBuffer()
        displayReads[last][5] = DispatchTime.now().uptimeNanoseconds
        if let pixels, let surface = CVPixelBufferGetIOSurface(pixels),
           let match = queued.last(where: { $0.surfaceID == IOSurfaceGetID(surface.takeUnretainedValue()) }) {
            displayReads[last][6] = UInt64(match.ordinal)
        }
    }

    /// Written while nothing is being enqueued and at stop, so no file work lands in a burst of frames.
    @MainActor
    private func writeDisplayReads() {
        guard Self.secondReadDelayMs > 0, displayReadsChanged else { return }
        displayReadsChanged = false
        do {
            let cache = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true)
            let directory = cache.appendingPathComponent("8Remote", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // Software times only: a read says which buffer the renderer reports, not when it lit the panel.
            let report: [String: Any] = [
                "version": 1, "active": stopped ? 0 : 1, "secondReadDelayMs": Self.secondReadDelayMs,
                "omittedTicks": omittedDisplayReads, "omittedEnqueues": omittedDisplayEnqueues,
                "ticks": displayReads, "enqueues": displayEnqueues
            ]
            let bytes = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
            try bytes.write(to: directory.appendingPathComponent("av-display-reads.json"), options: .atomic)
        } catch {
            // The report is optional and holds only counters and timestamps.
        }
    }

    @MainActor
    private func sample(_ now: CFTimeInterval) {
        if (lastEnqueueTime.map { now - $0 >= 1.5 }) ?? true { writeDisplayReads() }
        sampleCount += 1
        if samples.count == 60 { samples.removeFirst() }
        samples.append([
            "elapsedSeconds": now - began, "sampleSeconds": now - lastSample,
            "observedBuffers": Double(observations), "enqueuedBuffers": Double(enqueued),
            "replacedBeforeEnqueue": Double(lock.withLock { replacements }),
            "nilObservations": Double(nilObservations), "unknownObservations": Double(unknownObservations),
            "unmatchableEnqueues": Double(unbackedEnqueues), "sampleBufferFailures": Double(formatFailures),
            "backedUpTicks": Double(backedUpTicks), "observedGapsOver25Ms": Double(observationGaps),
            "totalEnqueueToObservationMs": observationDelayMs, "maximumEnqueueToObservationMs": maximumObservationDelayMs,
            "totalReadyToObservationMs": totalReadyToObservationMs
        ])
        lastSample = now
        writeReport()
    }

    @MainActor
    @available(iOS 17.4, *)
    private func loadMetrics(_ renderer: AVSampleBufferVideoRenderer) {
        guard Self.diagnosticsEnabled, !metricsPending else { return }
        metricsPending = true
        renderer.loadVideoPerformanceMetrics { [weak self] snapshot in
            DispatchQueue.main.async {
                guard let self, !self.stopped else { return }
                self.metricsPending = false
                if let snapshot {
                    self.metrics = [
                        "totalFrames": Double(snapshot.totalNumberOfFrames),
                        "droppedFrames": Double(snapshot.numberOfDroppedFrames),
                        "corruptedFrames": Double(snapshot.numberOfCorruptedFrames),
                        "optimizedCompositingFrames": Double(snapshot.numberOfFramesDisplayedUsingOptimizedCompositing),
                        "totalAccumulatedFrameDelayMs": snapshot.totalAccumulatedFrameDelay * 1_000
                    ].filter { $0.value.isFinite }
                }
                self.writeReport()
            }
        }
    }

    @MainActor
    private func writeReport() {
        if let generation { onScrollDisplayReport?(generation, stopped) }
        guard Self.diagnosticsEnabled else { return }
        do {
            let cache = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true)
            let directory = cache.appendingPathComponent("8Remote", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // Observations are display-link polls and may miss intermediate frames.
            // Neither this report nor AV aggregate counters include scanout timestamps.
            let report: [String: Any] = [
                "version": 1, "active": stopped ? 0 : 1, "samples": samples,
                "avMetrics": metrics, "scheduledTiming": Self.scheduledTiming ? 1 : 0,
                "displayLinkPaced": Self.displayLinkPaced ? 1 : 0,
                "displayLinkDelayMs": Self.displayLinkDelayMs,
                "scheduledLeadMs": Self.scheduledLeadMs
            ]
            let bytes = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
            try bytes.write(to: directory.appendingPathComponent("av-performance.json"), options: .atomic)
        } catch {
            // The report is optional and never contains pixel data or credentials.
        }
    }

    struct CheckGeometry {
        let generation: UUID
        let ordinal: Int
        let revision: UInt64
        let viewport: VideoViewport
        let canvas: CGSize
        let image: CGRect
        let remote: CGSize
    }

    @MainActor
    func checkGeometry() -> CheckGeometry? {
        guard VideoRenderer.runsAVCheck, mappingOpen, let appliedViewport,
              let observedGeometry, isCurrent(observedGeometry.generation), lastObservedOrdinal > 0 else { return nil }
        return CheckGeometry(generation: observedGeometry.generation, ordinal: lastObservedOrdinal,
                             revision: geometryRevision, viewport: appliedViewport, canvas: container.bounds.size,
                             image: layer.frame, remote: observedGeometry.remote)
    }

    @MainActor
    func holdAVCheckFrame() {
        guard VideoRenderer.runsAVCheck, holdUntil == nil else { return }
        // Live decoding and ACKs continue. The deadline is enforced on every drain.
        holdUntil = CACurrentMediaTime() + 20
    }

    @MainActor
    func showAVFocusCheck(in view: UIView) {
        showLabel("8Remote AV keyboard focus check", in: view)
    }

    @MainActor
    private func showLabel(_ text: String, in view: UIView) {
        let label = self.label ?? UILabel()
        label.text = text
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .white
        label.backgroundColor = .black
        label.isUserInteractionEnabled = false
        label.sizeToFit()
        label.frame.origin = CGPoint(x: 8, y: 8)
        if label.superview == nil { view.addSubview(label) }
        self.label = label
    }

    @MainActor
    func blockFocusCheckMapping(_ blocked: Bool) {
        guard VideoRenderer.runsAVCheck else { return }
        focusCheckMappingBlocked = blocked
        if blocked { invalidateMapping() }
    }

    @MainActor
    func finishAVCheck() {
        holdUntil = nil
        onCheckTick = nil
        if Self.diagnosticsEnabled {
            label?.text = "8Remote AV renderer experiment · view only"
            label?.sizeToFit()
        } else {
            label?.removeFromSuperview()
            label = nil
        }
    }

    #endif

    @MainActor
    func stop() {
        guard !stopped else { return }
        stopped = true
        #if DEBUG
        finishAVCheck()
        #endif
        invalidateMapping()
        lock.withLock {
            accepting = false
            firstOffer = nil
            lastOfferedOrdinal = 0
            pending = nil
        }
        displayLink?.invalidate()
        displayLink = nil
        if #available(iOS 17.4, *) { layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil) }
        container.removeFromSuperlayer()
        queued.removeAll()
        #if DEBUG
        label?.removeFromSuperview()
        label = nil
        secondReadTimer?.cancel()
        secondReadTimer = nil
        writeDisplayReads()
        writeReport()
        #endif
    }
}

extension RemoteVideoView: CAMetalDisplayLinkDelegate {
    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        guard link === metalDisplayLink, window != nil else { return }
        let callbackTime = CACurrentMediaTime()
        let delta = update.targetTimestamp - lastMetalTargetTimestamp
        lastMetalTargetTimestamp = update.targetTimestamp
        let period = (0.003...0.05).contains(delta) ? delta : (1.0 / Double(max(30, preferredFramesPerSecond)))
        session?.renderer?.recordDisplayVsync(targetTimestamp: update.targetTimestamp, duration: period)
        #if DEBUG
        if VideoRenderer.usesMetalDeadlineFill {
            clearMetalDeadlineUpdate()
            guard let renderer = session?.renderer, renderer === metalDeadlineRenderer else { return }
            if !renderer.draw(in: self, update: update, callbackTime: callbackTime) {
                armMetalDeadlineUpdate(update, callbackTime: callbackTime, renderer: renderer)
            }
            return
        }
        #endif
        let maximumDelay = min(0.024, 1.0 / Double(max(1, preferredFramesPerSecond)) - 0.001)
        pendingMetalDisplayTimer?.cancel()
        pendingMetalDisplayTimer = nil
        pendingMetalDisplayTimerToken = nil
        #if DEBUG
        pendingMetalDisplayDraw?.cancel()
        pendingMetalDisplayDraw = nil
        #endif
        let delay = update.targetTimestamp - VideoRenderer.metalLateLatchLeadSeconds - CACurrentMediaTime()
        guard VideoRenderer.usesLateMetalLatch, delay >= 0.001, delay <= maximumDelay else {
            session?.renderer?.draw(in: self, update: update, callbackTime: callbackTime)
            return
        }
        // Hold just this refresh's drawable until closer to its render deadline.
        // The renderer selects from its existing newest-picture slot at that point.
        let token = UUID()
        pendingMetalDisplayTimerToken = token
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.schedule(deadline: .now() + .nanoseconds(Int(delay * 1_000_000_000)), leeway: .nanoseconds(0))
        timer.setEventHandler { [weak self, weak link] in
            MainActor.assumeIsolated {
                guard let self, self.pendingMetalDisplayTimerToken == token else { return }
                self.pendingMetalDisplayTimer?.cancel()
                self.pendingMetalDisplayTimer = nil
                self.pendingMetalDisplayTimerToken = nil
                guard let link, link === self.metalDisplayLink, self.window != nil,
                      CACurrentMediaTime() < update.targetTimestamp else { return }
                self.session?.renderer?.draw(in: self, update: update, callbackTime: callbackTime)
            }
        }
        pendingMetalDisplayTimer = timer
        timer.resume()
    }
}

#endif

private extension MTKView {
    func configureVideo(_ renderer: VideoRenderer) {
        delegate = renderer
        colorPixelFormat = .bgra8Unorm
        clearColor = MTLClearColorMake(0, 0, 0, 1)
        preferredFramesPerSecond = 60
        #if os(iOS)
        if VideoRenderer.drawsOnArrival || VideoRenderer.usesAVRenderer || VideoRenderer.usesMetalDisplayLink { isPaused = true }
        #endif
        #if DEBUG
        let drawableCount = ProcessInfo.processInfo.environment["EIGHTREMOTE_DRAWABLE_COUNT"] == "2" ? 2 : 3
        #else
        let drawableCount = 3
        #endif
        (layer as? CAMetalLayer)?.maximumDrawableCount = drawableCount
        #if DEBUG && os(iOS)
        applyOpaqueRendering()
        #endif
    }

    #if DEBUG && os(iOS)
    func applyOpaqueRendering() {
        guard usesOpaqueRendering else { return }
        // The render pass clears all pixels to opaque black before drawing the video.
        if !isOpaque { isOpaque = true }
        if let metalLayer = layer as? CAMetalLayer, !metalLayer.isOpaque {
            metalLayer.isOpaque = true
        }
    }
    #endif

    #if DEBUG
    func reportRenderConfiguration(to session: ViewerSession?) {
        let viewID = ObjectIdentifier(self)
        guard window != nil else {
            session?.clearRenderConfiguration(for: viewID)
            return
        }
        guard let metalLayer = layer as? CAMetalLayer else { return }
        session?.recordRenderConfiguration(ViewerRenderConfiguration(
            presentsWithTransaction: metalLayer.presentsWithTransaction ? 1 : 0,
            framebufferOnly: framebufferOnly ? 1 : 0,
            maximumDrawableCount: metalLayer.maximumDrawableCount,
            viewOpaque: isOpaque ? 1 : 0,
            layerOpaque: metalLayer.isOpaque ? 1 : 0
        ), for: viewID)
    }
    #endif

    func updateRefreshRate(_ maximum: Int?, session: ViewerSession?) {
        let displayRate = maximum.flatMap { $0 > 0 ? $0 : nil }
        let preferredRate = displayRate ?? 60
        if preferredFramesPerSecond != preferredRate {
            preferredFramesPerSecond = preferredRate
        }
        guard let displayRate, session?.maximumDisplayFPS != displayRate else { return }
        DispatchQueue.main.async { [weak self, weak session] in
            guard let self, self.window != nil, self.preferredFramesPerSecond == displayRate else { return }
            session?.updateDisplayRefreshRate(displayRate)
        }
    }

    func normalized(_ point: CGPoint, session: ViewerSession?) -> CGPoint? {
        session?.renderer?.normalized(point, in: bounds.size, viewID: ObjectIdentifier(self))
    }
}
