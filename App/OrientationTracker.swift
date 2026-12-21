import CoreMotion
import Foundation
import UIKit

/// fix8: alternate orientation signals.
///
/// fix7 relied on SCStreamFrameInfo.videoOrientation; on-device
/// (iOS 27.2.1, full-display capture) that attachment is simply not
/// delivered — raw stayed -1 sideways. So orientation now comes
/// from layered signals, resolved in StreamPipeline:
///   1. videoOrientation attachment (kept, in case it ever appears)
///   2. contentRect/screenRect aspect flipping landscape
///   3. CoreMotion gravity (this class)
///   4. UIDevice orientation notifications (this class)
/// plus a manual override in the UI as escape hatch.
///
/// Physical posture naming (unambiguous, no Apple convention soup):
///   .portrait             top edge up
///   .upsideDown           top edge down
///   .topEdgeLeft          phone rotated CCW, top edge pointing
///                         left, home indicator on the right
///                         (UIDeviceOrientation.landscapeLeft,
///                          interface landscapeRight)
///   .topEdgeRight         phone rotated CW, top edge pointing
///                         right, home indicator on the left
///                         (UIDeviceOrientation.landscapeRight,
///                          interface landscapeLeft)
///
/// Gravity mapping (CMDeviceMotion.gravity, device coords:
/// +x toward right edge, +y toward top edge; gravity points down):
///   portrait      gravity.y ≈ -1
///   upsideDown    gravity.y ≈ +1
///   topEdgeLeft   gravity.x ≈ -1  (right edge points up, so down
///                                  is toward the left edge, -x)
///   topEdgeRight  gravity.x ≈ +1
/// Content in the portrait capture buffer follows: topEdgeLeft
/// means UI top toward buffer-left (content 90° CCW in buffer,
/// rotate CW to upright); topEdgeRight is the mirror. Pipeline
/// owns that mapping; stats expose raw gravity so a flipped
/// assumption is visible in one report.
///
/// Background delivery: there is no motion background mode; updates
/// keep arriving only while the process runs. Our silent-audio
/// keepalive (fix4) keeps the process running in the background,
/// which is the same mechanism capture/encode rely on — expected
/// to work, but unproven until Zach's test. Manual override and
/// the gravity readout are the insurance/diagnosis.
final class OrientationTracker: @unchecked Sendable {

    enum Posture: Equatable {
        case unknown
        case portrait
        case upsideDown
        case topEdgeLeft
        case topEdgeRight

        var isLandscape: Bool {
            self == .topEdgeLeft || self == .topEdgeRight
        }
    }

    private let lock = NSLock()
    private var motionPosture: Posture = .unknown
    private var devicePosture: Posture = .unknown
    private var gravityX: Double = 0
    private var gravityY: Double = 0
    private var lastMotionUpdate: Date?
    private var candidate: Posture = .unknown
    private var candidateSince: Date?

    private let motionManager = CMMotionManager()
    private let motionQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "shadowcast.motion"
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    private var orientationObserver: NSObjectProtocol?
    private var running = false

    // MARK: - Lifecycle (call from main actor / main thread)

    func start() {
        lock.lock()
        guard !running else { lock.unlock(); return }
        running = true
        motionPosture = .unknown
        devicePosture = .unknown
        candidate = .unknown
        candidateSince = nil
        lastMotionUpdate = nil
        lock.unlock()

        // CoreMotion gravity at 10 Hz: plenty for orientation,
        // negligible CPU. Fall back to raw accelerometer (same
        // sign convention at rest) if device motion is unavailable.
        motionManager.deviceMotionUpdateInterval = 0.1
        motionManager.accelerometerUpdateInterval = 0.1
        if motionManager.isDeviceMotionAvailable {
            motionManager.startDeviceMotionUpdates(to: motionQueue) { [weak self] motion, _ in
                guard let gravity = motion?.gravity else { return }
                self?.recordGravity(x: gravity.x, y: gravity.y, z: gravity.z)
            }
        } else if motionManager.isAccelerometerAvailable {
            motionManager.startAccelerometerUpdates(to: motionQueue) { [weak self] data, _ in
                guard let accel = data?.acceleration else { return }
                self?.recordGravity(x: accel.x, y: accel.y, z: accel.z)
            }
        } else {
            NSLog("ShadowCast: no motion sensors available")
        }

        // UIDevice orientation (tertiary; notifications may not
        // fire while backgrounded, hence motion is primary).
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        recordDeviceOrientation(UIDevice.current.orientation)
        orientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
            self?.recordDeviceOrientation(UIDevice.current.orientation)
        }
    }

    func stop() {
        lock.lock()
        guard running else { lock.unlock(); return }
        running = false
        lock.unlock()
        motionManager.stopDeviceMotionUpdates()
        motionManager.stopAccelerometerUpdates()
        if let orientationObserver {
            NotificationCenter.default.removeObserver(orientationObserver)
            self.orientationObserver = nil
        }
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
    }

    // MARK: - Signal intake

    private func recordGravity(x: Double, y: Double, z: Double) {
        let now = Date()
        lock.lock()
        gravityX = x
        gravityY = y
        lastMotionUpdate = now

        // Flat on a table (z dominant): orientation is meaningless;
        // keep the last posture rather than flapping.
        if abs(z) > 0.8 {
            candidate = .unknown
            candidateSince = nil
            lock.unlock()
            return
        }

        // Dominant-axis classification with hysteresis margin so
        // diagonal holds don't oscillate.
        let posture: Posture
        if abs(y) > 0.65 && abs(y) > abs(x) + 0.25 {
            posture = y < 0 ? .portrait : .upsideDown
        } else if abs(x) > 0.65 && abs(x) > abs(y) + 0.25 {
            posture = x < 0 ? .topEdgeLeft : .topEdgeRight
        } else {
            // In-between angle: keep current, reset debounce.
            candidate = .unknown
            candidateSince = nil
            lock.unlock()
            return
        }

        if posture == motionPosture {
            candidate = .unknown
            candidateSince = nil
        } else if posture == candidate, let since = candidateSince {
            // Debounce ~0.5 s: rotation animation + hand wobble
            // shouldn't trigger encoder session churn.
            if now.timeIntervalSince(since) >= 0.5 {
                motionPosture = posture
                candidate = .unknown
                candidateSince = nil
            }
        } else {
            candidate = posture
            candidateSince = now
        }
        lock.unlock()
    }

    private func recordDeviceOrientation(_ orientation: UIDeviceOrientation) {
        let posture: Posture
        switch orientation {
        case .portrait: posture = .portrait
        case .portraitUpsideDown: posture = .upsideDown
        case .landscapeLeft: posture = .topEdgeLeft
        case .landscapeRight: posture = .topEdgeRight
        default: return // faceUp/faceDown/unknown: keep last
        }
        lock.lock()
        devicePosture = posture
        lock.unlock()
    }

    // MARK: - Readout (any queue)

    struct Snapshot {
        var motionPosture: Posture = .unknown
        var devicePosture: Posture = .unknown
        var gravityX: Double = 0
        var gravityY: Double = 0
        /// Seconds since last motion sample; -1 if none yet.
        /// Growing while backgrounded = motion delivery stalled.
        var motionAgeSeconds: Double = -1
    }

    var snapshot: Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(
            motionPosture: motionPosture,
            devicePosture: devicePosture,
            gravityX: gravityX,
            gravityY: gravityY,
            motionAgeSeconds: lastMotionUpdate.map { Date().timeIntervalSince($0) } ?? -1)
    }
}
