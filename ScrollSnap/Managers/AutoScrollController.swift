//
//  AutoScrollController.swift
//  ScrollSnap
//

import AppKit
import ApplicationServices

/// Accessibility trust, which macOS requires before an app may post synthetic input events.
enum AccessibilityPermission {
    static var isGranted: Bool {
        AXIsProcessTrusted()
    }

    /// Asks macOS to show the "grant Accessibility access" prompt for ScrollSnap.
    @discardableResult
    static func request() -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    static func openSettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ) else {
            return
        }

        NSWorkspace.shared.open(url)
    }
}

/// Scroll speed presets, expressed in points per second.
enum AutoScrollSpeed: String, CaseIterable {
    case slow
    case medium
    case fast

    static let storageKey = Constants.AutoScroll.speedKey
    static let defaultValue: AutoScrollSpeed = .medium

    var pointsPerSecond: CGFloat {
        switch self {
        case .slow:
            return 60
        case .medium:
            return 150
        case .fast:
            return 300
        }
    }

    var localizedTitle: String {
        switch self {
        case .slow:
            return LocalizationResolver.string("Slow", fallback: "Slow")
        case .medium:
            return LocalizationResolver.string("Medium", fallback: "Medium")
        case .fast:
            return LocalizationResolver.string("Fast", fallback: "Fast")
        }
    }

    static func current(userDefaults: UserDefaults = .standard) -> AutoScrollSpeed {
        guard let storedValue = userDefaults.string(forKey: storageKey),
              let speed = AutoScrollSpeed(rawValue: storedValue) else {
            return defaultValue
        }

        return speed
    }
}

/// User preferences for the automatic scrolling that can drive a scrolling capture.
enum AutoScrollSettings {
    static func isEnabled(userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.object(forKey: Constants.AutoScroll.enabledKey) as? Bool ?? false
    }

    static func stopsAtEnd(userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.object(forKey: Constants.AutoScroll.stopsAtEndKey) as? Bool ?? true
    }
}

/// Posts synthetic scroll wheel events into the captured region so a scrolling capture can run hands-free.
///
/// macOS only delivers synthesized events when the process is trusted for Accessibility, so the
/// controller refuses to start until permission is granted. Scroll events are routed to the window
/// under the pointer, which is why the pointer is parked inside the capture region while scrolling
/// and restored afterwards.
@MainActor
final class AutoScrollController {
    private let eventSource = CGEventSource(stateID: .hidSystemState)
    private var timer: Timer?
    private var targetRect: NSRect = .zero
    private var pointsPerSecond: CGFloat = AutoScrollSpeed.defaultValue.pointsPerSecond
    private var pendingScroll: CGFloat = 0
    private var restoreCursorLocation: CGPoint?

    private(set) var isRunning = false
    /// Whether the last tick actually posted an event. Scrolling pauses while the pointer is away
    /// from the capture region, and a paused scroller must not look like content that stopped moving.
    private(set) var isDelivering = false
    private(set) var startedAt: Date?

    var elapsed: TimeInterval {
        guard let startedAt else { return 0 }
        return Date().timeIntervalSince(startedAt)
    }

    // MARK: - Lifecycle

    /// Starts scrolling the content underneath `rectangle`.
    /// - Returns: `false` when Accessibility permission is missing, in which case nothing is posted.
    @discardableResult
    func start(in rectangle: NSRect, speed: AutoScrollSpeed = .current()) -> Bool {
        stop()

        guard AccessibilityPermission.isGranted else { return false }

        targetRect = rectangle
        pointsPerSecond = speed.pointsPerSecond
        pendingScroll = 0

        // Scroll wheel events land in the window under the pointer, so park it inside the region
        // once when the user left it somewhere else. This is the only time the pointer is moved.
        if !rectangle.contains(NSEvent.mouseLocation) {
            restoreCursorLocation = Self.displayLocation(for: NSEvent.mouseLocation)
            warpCursor(to: Self.displayLocation(for: NSPoint(x: rectangle.midX, y: rectangle.midY)))
        }

        isRunning = true
        startedAt = Date()

        let timer = Timer(timeInterval: Constants.AutoScroll.tickInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        return true
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        isRunning = false
        isDelivering = false
        startedAt = nil
        pendingScroll = 0

        if let restoreCursorLocation {
            warpCursor(to: restoreCursorLocation)
            self.restoreCursorLocation = nil
        }
    }

    /// Keeps the scroll target aligned when the selection is moved mid-capture.
    func updateTarget(to rectangle: NSRect) {
        guard isRunning else { return }
        targetRect = rectangle
    }

    // MARK: - Event Posting

    private func tick() {
        guard isRunning else { return }

        // The system delivers scroll events to the window under the pointer. Rather than dragging the
        // pointer back — which would fight the user for control of their own cursor — scrolling
        // simply pauses whenever they move it out of the capture region.
        guard targetRect.contains(NSEvent.mouseLocation) else {
            isDelivering = false
            pendingScroll = 0
            return
        }

        pendingScroll += pointsPerSecond * CGFloat(Constants.AutoScroll.tickInterval)
        let wholePoints = pendingScroll.rounded(.towardZero)
        guard wholePoints >= 1 else { return }
        pendingScroll -= wholePoints

        // Negative wheel deltas scroll towards the end of the content.
        guard let event = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: .pixel,
            wheelCount: 1,
            wheel1: Int32(-wholePoints),
            wheel2: 0,
            wheel3: 0
        ) else {
            return
        }

        // Deliberately no `event.location`: setting it on a posted scroll event moves the pointer,
        // which pins the cursor in place for as long as the capture runs.
        event.flags = []
        event.post(tap: .cghidEventTap)
        isDelivering = true
    }

    private func warpCursor(to location: CGPoint) {
        CGWarpMouseCursorPosition(location)
        // Re-couple the hardware mouse with the cursor, which warping briefly suspends.
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    /// Converts a bottom-left AppKit screen point into the top-left global display space CoreGraphics uses.
    private static func displayLocation(for point: NSPoint) -> CGPoint {
        guard let primaryScreen = NSScreen.screens.first else {
            return CGPoint(x: point.x, y: point.y)
        }

        return CGPoint(x: point.x, y: primaryScreen.frame.maxY - point.y)
    }
}
