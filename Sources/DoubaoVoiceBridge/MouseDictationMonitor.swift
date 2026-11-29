import AppKit
import ApplicationServices
import Carbon.HIToolbox
import os.log

final class MouseDictationMonitor {
    static let preferenceKey = "mouseHoldDictationEnabled"

    private let logger = Logger(subsystem: "com.lyp.DoubaoVoiceBridge", category: "mouse-dictation")
    private let canBegin: (NSRunningApplication) -> Bool
    private let keyboardSource = CGEventSource(stateID: .privateState)
    private var voiceFilter: SyntheticVoiceKeyFilter?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var activationObserver: NSObjectProtocol?
    private var pending: DispatchWorkItem?
    private var pressLocation: CGPoint?
    private var releaseEvent: CGEvent?

    init(canBegin: @escaping (NSRunningApplication) -> Bool) {
        self.canBegin = canBegin
    }

    var isRecording: Bool { releaseEvent != nil }

    func start() -> Bool {
        if let tap { return CGEvent.tapIsEnabled(tap: tap) }

        let filter = SyntheticVoiceKeyFilter(key: .rightCommand)
        guard filter.start() else { return false }
        let eventTypes: [CGEventType] = [
            .leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown,
            .otherMouseDown, .scrollWheel, .keyDown, .flagsChanged
        ]
        let mask = eventTypes.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, context in
            if let context {
                let monitor = Unmanaged<MouseDictationMonitor>.fromOpaque(context).takeUnretainedValue()
                monitor.handle(type, event: event)
            }
            return Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: mask, callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        guard let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
            CFMachPortInvalidate(tap)
            return false
        }
        self.voiceFilter = filter
        self.tap = tap
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            if self?.isRecording == true { self?.finish() }
        }
        logger.notice("Mouse dictation monitor started")
        return true
    }

    func stop() {
        finish()
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
            self.activationObserver = nil
        }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
        voiceFilter = nil
    }

    private func handle(_ type: CGEventType, event: CGEvent) {
        let marker = event.getIntegerValueField(.eventSourceUserData)
        guard marker != ControlHoldMonitor.syntheticEventMarker,
              marker != HandsFreeShortcutSession.eventMarker else { return }

        switch type {
        case .leftMouseDown:
            finish()
            let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift, .maskSecondaryFn]
            guard event.flags.intersection(modifiers).isEmpty,
                  event.getIntegerValueField(.mouseEventClickState) <= 1 else { return }
            pressLocation = event.location
            let work = DispatchWorkItem { [weak self] in self?.beginIfInEditor() }
            pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500), execute: work)
        case .leftMouseDragged:
            guard let pressLocation else { return }
            let dx = event.location.x - pressLocation.x
            let dy = event.location.y - pressLocation.y
            if dx * dx + dy * dy > 25 { finish() }
        case .leftMouseUp:
            finish(mouseReleased: true)
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            finish()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        default:
            finish()
        }
    }

    private func beginIfInEditor() {
        pending = nil
        guard let pressLocation, let app = NSWorkspace.shared.frontmostApplication,
              canBegin(app), !IsSecureEventInputEnabled(), voiceFilter?.isEnabled == true,
              Self.isFocusedEditor(at: pressLocation, pid: app.processIdentifier),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
              let down = LocalVoiceKey.rightCommand.makeEvent(down: true, rightControlHeld: false, voiceSource: keyboardSource),
              let up = LocalVoiceKey.rightCommand.makeEvent(down: false, rightControlHeld: false, voiceSource: keyboardSource) else {
            self.pressLocation = nil
            return
        }
        releaseEvent = up
        down.post(tap: .cghidEventTap)
        logger.notice("Mouse dictation started")
    }

    private func finish(mouseReleased: Bool = false) {
        pending?.cancel()
        pending = nil
        pressLocation = nil
        if let releaseEvent {
            self.releaseEvent = nil
            releaseEvent.post(tap: .cghidEventTap)
            logger.notice("Mouse dictation ended (mouse released: \(mouseReleased, privacy: .public))")
        }
    }

    private static func isFocusedEditor(at point: CGPoint, pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        guard let focused: AXUIElement = attribute(app, kAXFocusedUIElementAttribute),
              let role: String = attribute(focused, kAXRoleAttribute),
              [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role),
              attribute(focused, kAXSubroleAttribute) as String? != kAXSecureTextFieldSubrole,
              attribute(focused, kAXEnabledAttribute) as Bool? != false else { return false }

        var settable = DarwinBoolean(false)
        let editable: Bool? = attribute(focused, "AXEditable")
        if editable != true {
            guard AXUIElementIsAttributeSettable(focused, kAXSelectedTextAttribute as CFString, &settable) == .success,
                  settable.boolValue else { return false }
        }

        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success else { return false }
        for _ in 0..<8 {
            guard let element = hit else { return false }
            if CFEqual(element, focused) { return true }
            hit = attribute(element, kAXParentAttribute)
        }
        return false
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }
}
