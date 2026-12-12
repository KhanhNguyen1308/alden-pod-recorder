import AVFoundation
import Foundation

/// Observes hardware volume button presses via KVO on AVAudioSession.outputVolume.
/// Disabled by default; debounced 0.5 s; ignores presses while recording speech.
final class VolumeButtonObserver {
    private var volumeObservation: NSKeyValueObservation?
    private let lock = NSLock()
    private var lastHandledTime: TimeInterval = 0
    private var isEnabled = false
    private var ignoreEvents = true

    var onVolumeRetake: (() -> Void)?

    func start() {
        stop()
        let session = AVAudioSession.sharedInstance()
        lock.lock()
        isEnabled = true
        ignoreEvents = true
        lastHandledTime = Date().timeIntervalSince1970
        lock.unlock()

        volumeObservation = session.observe(\.outputVolume, options: [.old, .new]) { [weak self] _, change in
            guard let self = self else { return }
            let oldVal = change.oldValue ?? -1
            let newVal = change.newValue ?? -1
            guard oldVal != newVal else { return }

            let now = Date().timeIntervalSince1970
            self.lock.lock()
            let active = self.isEnabled && !self.ignoreEvents
            let elapsed = now - self.lastHandledTime
            if !active || elapsed < 0.5 {
                self.lock.unlock()
                return
            }
            self.lastHandledTime = now
            self.lock.unlock()

            self.onVolumeRetake?()
        }
    }

    func setAcceptingEvents(_ accepting: Bool) {
        lock.lock()
        ignoreEvents = !accepting
        lock.unlock()
    }

    func stop() {
        lock.lock()
        isEnabled = false
        ignoreEvents = true
        lock.unlock()
        volumeObservation?.invalidate()
        volumeObservation = nil
    }

    deinit {
        stop()
    }
}
