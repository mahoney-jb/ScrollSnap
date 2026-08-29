import AppKit
import XCTest
@testable import ScrollSnap

final class AutoScrollSettingsTests: XCTestCase {
    private let suiteName = "com.scrollsnap.tests.autoscroll"
    private var userDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        userDefaults = UserDefaults(suiteName: suiteName)
        userDefaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        userDefaults.removePersistentDomain(forName: suiteName)
        userDefaults = nil
        super.tearDown()
    }

    func testAutoScrollIsOptInAndStopsAtTheEndByDefault() {
        XCTAssertFalse(AutoScrollSettings.isEnabled(userDefaults: userDefaults))
        XCTAssertTrue(AutoScrollSettings.stopsAtEnd(userDefaults: userDefaults))
    }

    func testStoredPreferencesOverrideDefaults() {
        userDefaults.set(true, forKey: Constants.AutoScroll.enabledKey)
        userDefaults.set(false, forKey: Constants.AutoScroll.stopsAtEndKey)

        XCTAssertTrue(AutoScrollSettings.isEnabled(userDefaults: userDefaults))
        XCTAssertFalse(AutoScrollSettings.stopsAtEnd(userDefaults: userDefaults))
    }

    func testUnknownSpeedFallsBackToTheDefault() {
        userDefaults.set("turbo", forKey: AutoScrollSpeed.storageKey)
        XCTAssertEqual(AutoScrollSpeed.current(userDefaults: userDefaults), AutoScrollSpeed.defaultValue)

        userDefaults.set(AutoScrollSpeed.fast.rawValue, forKey: AutoScrollSpeed.storageKey)
        XCTAssertEqual(AutoScrollSpeed.current(userDefaults: userDefaults), .fast)
    }

    func testSpeedPresetsIncreaseMonotonically() {
        XCTAssertLessThan(AutoScrollSpeed.slow.pointsPerSecond, AutoScrollSpeed.medium.pointsPerSecond)
        XCTAssertLessThan(AutoScrollSpeed.medium.pointsPerSecond, AutoScrollSpeed.fast.pointsPerSecond)
    }

    /// A frame arrives every `Constants.Capture.frameInterval`, so the fastest preset still has to
    /// leave enough overlap for `VisionOffsetEstimator` to match consecutive frames.
    func testFastestSpeedKeepsFramesOverlapping() {
        let shortestSupportedSelection: CGFloat = 150
        let movementPerFrame = AutoScrollSpeed.fast.pointsPerSecond * Constants.Capture.frameInterval

        XCTAssertLessThan(movementPerFrame, shortestSupportedSelection * 0.85)
    }
}

@MainActor
final class StitchingFrameObserverTests: XCTestCase {
    func testObserverReportsMeasuredMovementAndUnmatchedFrames() async {
        let manager = StitchingManager(offsetEstimator: ScriptedOffsetEstimator([20, nil]))
        let recorder = MovementRecorder()
        manager.setFrameObserver { recorder.append($0) }

        manager.startStitching(with: makeImage())
        manager.addImage(makeImage())
        manager.addImage(makeImage())
        _ = await manager.stopStitching()

        let movements = recorder.movements
        XCTAssertEqual(movements.count, 2)
        XCTAssertEqual(movements.first ?? nil, 20)
        XCTAssertNil(movements.last ?? nil)
    }

    func testObserverIsNotCalledAfterStitchingStops() async {
        let manager = StitchingManager(offsetEstimator: ScriptedOffsetEstimator([20, 20]))
        let recorder = MovementRecorder()
        manager.setFrameObserver { recorder.append($0) }

        manager.startStitching(with: makeImage())
        manager.addImage(makeImage())
        _ = await manager.stopStitching()
        manager.addImage(makeImage())
        _ = await manager.stopStitching()

        XCTAssertEqual(recorder.movements.count, 1)
    }

    /// A stale reference frame can report a jump no commanded scroll could have produced, which
    /// splices an already-captured band back into the image.
    func testCommandedSpeedRejectsAnImplausibleJump() async {
        let manager = StitchingManager(offsetEstimator: ScriptedOffsetEstimator([400]))
        manager.setMovementLimit(pointsPerSecond: AutoScrollSpeed.medium.pointsPerSecond)
        manager.startStitching(with: makeImage())
        manager.addImage(makeImage())

        let result = await manager.stopStitching()

        XCTAssertEqual(result?.size.height, 100, "The duplicated band must not be spliced in")
    }

    func testCommandedSpeedStillAcceptsRealisticMovement() async {
        let manager = StitchingManager(offsetEstimator: ScriptedOffsetEstimator([30]))
        manager.setMovementLimit(pointsPerSecond: AutoScrollSpeed.medium.pointsPerSecond)
        manager.startStitching(with: makeImage())
        manager.addImage(makeImage())

        let result = await manager.stopStitching()

        XCTAssertEqual(result?.size.height, 130)
    }

    func testManualScrollingHasNoMovementLimit() async {
        let manager = StitchingManager(offsetEstimator: ScriptedOffsetEstimator([80]))
        manager.setMovementLimit(pointsPerSecond: nil)
        manager.startStitching(with: makeImage())
        manager.addImage(makeImage())

        let result = await manager.stopStitching()

        XCTAssertEqual(result?.size.height, 180, "Hand scrolling has no predictable speed to check")
    }

    private func makeImage(width: CGFloat = 40, height: CGFloat = 100) -> NSImage {
        let context = CGContext(
            data: nil,
            width: Int(width),
            height: Int(height),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!

        context.setFillColor(NSColor.systemBlue.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return NSImage(cgImage: context.makeImage()!, size: NSSize(width: width, height: height))
    }
}

private final class MovementRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [CGFloat?] = []

    var movements: [CGFloat?] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ movement: CGFloat?) {
        lock.lock()
        defer { lock.unlock() }
        storage.append(movement)
    }
}

private final class ScriptedOffsetEstimator: VerticalOffsetEstimating {
    private let lock = NSLock()
    private var offsets: [CGFloat?]

    init(_ offsets: [CGFloat?]) {
        self.offsets = offsets
    }

    func estimate(from currentImage: CGImage, to previousImage: CGImage) -> OffsetEstimate? {
        lock.lock()
        defer { lock.unlock() }

        guard !offsets.isEmpty, let offset = offsets.removeFirst() else { return nil }
        return OffsetEstimate(translation: CGPoint(x: 0, y: offset), confidence: 1, source: .bandConsensus)
    }
}
