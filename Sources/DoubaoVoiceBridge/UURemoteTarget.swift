import AppKit
import ApplicationServices

final class UURemoteTarget {
    let application: NSRunningApplication
    private var focusedWindow: AXUIElement?

    init(application: NSRunningApplication) {
        self.application = application
    }

    var isTerminated: Bool { application.isTerminated }
    var processIdentifier: pid_t { application.processIdentifier }

    @discardableResult
    func captureFocusedWindow() -> Bool {
        focusedWindow = Self.copyFocusedWindow(pid: processIdentifier)
        return focusedWindow != nil
    }

    func activateOriginalWindow() {
        application.activate(options: [.activateIgnoringOtherApps])
        guard let focusedWindow else { return }
        AXUIElementPerformAction(focusedWindow, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(focusedWindow, kAXMainAttribute as CFString, kCFBooleanTrue)
    }

    func stillMatchesFocusedWindow() -> Bool {
        guard let focusedWindow else { return false }
        guard let current = Self.copyFocusedWindow(pid: processIdentifier) else { return false }
        return CFEqual(focusedWindow, current)
    }

    func containsRemoteScreen(at point: CGPoint) -> Bool {
        guard let focusedWindow,
              let children: [AXUIElement] = Self.attribute(focusedWindow, kAXChildrenAttribute),
              children.contains(where: Self.isRemoteDisplayIndicator),
              let position: AXValue = Self.attribute(focusedWindow, kAXPositionAttribute),
              let size: AXValue = Self.attribute(focusedWindow, kAXSizeAttribute) else { return false }
        var origin = CGPoint.zero
        var bounds = CGSize.zero
        guard AXValueGetValue(position, .cgPoint, &origin), AXValueGetValue(size, .cgSize, &bounds),
              CGRect(origin: origin, size: bounds).contains(point), point.y >= origin.y + 54 else { return false }

        let app = AXUIElementCreateApplication(processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success else { return false }
        for _ in 0..<5 {
            guard let element = hit else { return false }
            if CFEqual(element, focusedWindow) { return true }
            let role: String? = Self.attribute(element, kAXRoleAttribute)
            guard role == kAXGroupRole || role == kAXUnknownRole else { return false }
            hit = Self.attribute(element, kAXParentAttribute)
        }
        return false
    }

    private static func isRemoteDisplayIndicator(_ element: AXUIElement) -> Bool {
        let role: String? = attribute(element, kAXRoleAttribute)
        guard role == kAXImageRole else { return false }
        let description: String? = attribute(element, kAXDescriptionAttribute)
        let title: String? = attribute(element, kAXTitleAttribute)
        return [description, title].contains("control icon computer 24")
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    private static func copyFocusedWindow(pid: pid_t) -> AXUIElement? {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.15)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            appElement,
            kAXFocusedWindowAttribute as CFString,
            &value
        ) == .success,
              let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }
}
