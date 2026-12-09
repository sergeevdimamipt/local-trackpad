import CoreGraphics
import Foundation

#if os(iOS)
import SwiftUI
import UIKit

struct TrackpadSurface: UIViewRepresentable {
    let supportsExtendedInput: Bool
    let send: (PointerCommand) -> Void

    func makeUIView(context: Context) -> TrackpadView {
        let view = TrackpadView()
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ uiView: TrackpadView, context: Context) {
        uiView.supportsExtendedInput = supportsExtendedInput
        uiView.send = send
    }
}

final class TrackpadView: UIView {
    var supportsExtendedInput = false
    var send: ((PointerCommand) -> Void)?

    private var gesture = TrackpadTouchInterpreter()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        update(event: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        update(event: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        update(event: event, endingLocation: touches.first?.location(in: self))
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        gesture.cancel()
        update(event: event)
    }

    private func update(event: UIEvent?, endingLocation: CGPoint? = nil) {
        guard let event else {
            gesture = TrackpadTouchInterpreter()
            return
        }
        let activeTouches = event.allTouches?.filter {
            $0.view === self && $0.phase != .ended && $0.phase != .cancelled
        } ?? []
        let touchCount = activeTouches.count
        let location: CGPoint?
        if touchCount == 0 {
            location = endingLocation
        } else {
            let sum = activeTouches.reduce(CGPoint.zero) { partial, touch in
                let point = touch.location(in: self)
                return CGPoint(x: partial.x + point.x, y: partial.y + point.y)
            }
            location = CGPoint(x: sum.x / CGFloat(touchCount), y: sum.y / CGFloat(touchCount))
        }
        if let command = gesture.update(
            count: touchCount, location: location, timestamp: event.timestamp, supportsExtendedInput: supportsExtendedInput
        ) {
            send?(command)
        }
    }
}
#endif

struct TrackpadTouchInterpreter {
    private static let tapRadius: CGFloat = 6
    private static let tapDuration: TimeInterval = 0.25
    private static let swipeDistance: CGFloat = 38

    private var touchCount = 0
    private var previousLocation: CGPoint?
    private var startLocation: CGPoint?
    private var startedAt: TimeInterval = 0
    private var potentialTap = false
    private var sequenceConsumed = false
    private var remainder = CGPoint.zero

    mutating func update(count: Int, location: CGPoint?, timestamp: TimeInterval, supportsExtendedInput: Bool) -> PointerCommand? {
        guard count > 0 else {
            defer { self = Self() }
            guard potentialTap, !sequenceConsumed, let location, let startLocation,
                  timestamp - startedAt <= Self.tapDuration,
                  distance(from: startLocation, to: location) <= Self.tapRadius else { return nil }
            return .leftClick
        }
        guard !sequenceConsumed, let location else { return nil }

        if count < touchCount || count > 4 {
            cancel()
            return nil
        }

        if count != touchCount {
            if touchCount == 0 {
                startedAt = timestamp
                potentialTap = count == 1
            } else {
                potentialTap = false
            }
            touchCount = count
            previousLocation = location
            startLocation = location
            remainder = .zero
            return nil
        }

        guard let previousLocation, let startLocation else { return nil }
        self.previousLocation = location
        if count == 1 {
            if potentialTap {
                guard timestamp - startedAt > Self.tapDuration
                        || distance(from: startLocation, to: location) > Self.tapRadius else { return nil }
                potentialTap = false
                return movement(from: startLocation, to: location, scrolling: false)
            }
            return movement(from: previousLocation, to: location, scrolling: false)
        }
        if count == 2 {
            return movement(from: previousLocation, to: location, scrolling: true)
        }
        guard supportsExtendedInput, let action = swipe(from: startLocation, to: location) else { return nil }
        sequenceConsumed = true
        return .key(action)
    }

    mutating func cancel() {
        potentialTap = false
        sequenceConsumed = true
    }

    private func distance(from start: CGPoint, to end: CGPoint) -> CGFloat {
        hypot(end.x - start.x, end.y - start.y)
    }

    private func swipe(from start: CGPoint, to end: CGPoint) -> TrackpadKey? {
        let x = end.x - start.x
        let y = end.y - start.y
        if abs(x) >= Self.swipeDistance, abs(x) >= abs(y) * 1.25 {
            return x < 0 ? .spaceLeft : .spaceRight
        }
        if abs(y) >= Self.swipeDistance, abs(y) >= abs(x) * 1.25 {
            return y < 0 ? .missionControl : .appExpose
        }
        return nil
    }

    private mutating func movement(from start: CGPoint, to end: CGPoint, scrolling: Bool) -> PointerCommand? {
        remainder.x += end.x - start.x
        remainder.y += end.y - start.y
        let limit = CGFloat(PointerCommand.maximumDelta)
        let x = Int16(max(-limit, min(limit, remainder.x.rounded(.towardZero))))
        let y = Int16(max(-limit, min(limit, remainder.y.rounded(.towardZero))))
        guard x != 0 || y != 0 else { return nil }
        remainder.x -= CGFloat(x)
        remainder.y -= CGFloat(y)
        return scrolling ? .scroll(x: x, y: y) : .move(x: x, y: y)
    }
}
