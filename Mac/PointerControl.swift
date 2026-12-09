import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

enum PointerControl {
    private struct ClickState {
        var location: CGPoint
        var timestamp: TimeInterval
        var count: Int
    }

    private static var leftClickState: ClickState?
    private static var rightClickState: ClickState?
    private static let keyboardSource = CGEventSource(stateID: .privateState)

    static var isAllowed: Bool {
        CGPreflightPostEventAccess()
    }

    static func requestAccess() {
        _ = CGRequestPostEventAccess()
    }

    static func apply(_ command: PointerCommand) {
        guard isAllowed else { return }

        switch command {
        case let .move(x, y):
            let current = CGEvent(source: nil)?.location ?? .zero
            let target = clampedPoint(CGPoint(x: current.x + CGFloat(x), y: current.y + CGFloat(y)))
            postMouse(.mouseMoved, at: target, button: .left)
        case let .scroll(x, y):
            guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                      wheelCount: 2, wheel1: -Int32(y), wheel2: -Int32(x), wheel3: 0) else { return }
            event.post(tap: .cghidEventTap)
        case .leftClick:
            click(button: .left)
        case .rightClick:
            click(button: .right)
        case .text(let text):
            if !text.isEmpty {
                postKey(kVK_ANSI_A, text: Array(text.utf16))
            }
        case .key(let key):
            switch key {
            case .backspace: postKey(kVK_Delete)
            case .enter: postKey(kVK_Return)
            case .spaceLeft: postKey(kVK_LeftArrow, flags: .maskControl)
            case .spaceRight: postKey(kVK_RightArrow, flags: .maskControl)
            case .missionControl: postKey(kVK_UpArrow, flags: .maskControl)
            case .appExpose: postKey(kVK_DownArrow, flags: .maskControl)
            }
        }
    }

    private static func postKey(_ code: Int, flags: CGEventFlags = [], text: [UniChar]? = nil) {
        guard let keyboardSource,
              let down = CGEvent(keyboardEventSource: keyboardSource, virtualKey: CGKeyCode(code), keyDown: true),
              let up = CGEvent(keyboardEventSource: keyboardSource, virtualKey: CGKeyCode(code), keyDown: false)
        else { return }
        for event in [down, up] {
            event.flags = flags
            text?.withUnsafeBufferPointer {
                event.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
            }
            event.post(tap: .cghidEventTap)
        }
    }

    private static func click(button: CGMouseButton) {
        let location = clampedPoint(CGEvent(source: nil)?.location ?? .zero)
        let now = ProcessInfo.processInfo.systemUptime
        let previous = button == .left ? leftClickState : rightClickState
        let count: Int
        if let previous,
           now - previous.timestamp <= NSEvent.doubleClickInterval,
           hypot(location.x - previous.location.x, location.y - previous.location.y) <= 4 {
            count = previous.count + 1
        } else {
            count = 1
        }

        let downType: CGEventType = button == .left ? .leftMouseDown : .rightMouseDown
        let upType: CGEventType = button == .left ? .leftMouseUp : .rightMouseUp
        postMouse(downType, at: location, button: button, clickState: count)
        postMouse(upType, at: location, button: button, clickState: count)

        let state = ClickState(location: location, timestamp: now, count: count)
        if button == .left {
            leftClickState = state
        } else {
            rightClickState = state
        }
    }

    private static func postMouse(_ type: CGEventType, at point: CGPoint,
                                  button: CGMouseButton, clickState: Int = 1) {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type,
                                  mouseCursorPosition: point, mouseButton: button) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
        event.post(tap: .cghidEventTap)
    }

    private static func clampedPoint(_ point: CGPoint) -> CGPoint {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return point }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return point }

        return displays.prefix(Int(count)).map { display in
            let bounds = CGDisplayBounds(display)
            return CGPoint(x: min(max(point.x, bounds.minX), bounds.maxX - 1),
                           y: min(max(point.y, bounds.minY), bounds.maxY - 1))
        }.min {
            hypot($0.x - point.x, $0.y - point.y) < hypot($1.x - point.x, $1.y - point.y)
        } ?? point
    }
}
