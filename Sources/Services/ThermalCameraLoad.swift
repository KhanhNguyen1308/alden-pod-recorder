import AVFoundation
import Foundation
import UIKit

/// Simulates rear camera thermal load (1280x720, 30 fps) without preview layer
/// and without adding any audio input or altering the application AVAudioSession.
final class ThermalCameraLoad: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "dev.local.podrecorder.thermalcamera")
    private var configured = false
    private var bgObserver: NSObjectProtocol?

    override init() {
        super.init()
        bgObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.stop()
        }
    }

    deinit {
        if let obs = bgObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        stop()
    }

    func start() -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .denied || status == .restricted {
            StorageManager.shared.appendEvent(type: "thermal_camera_denied", detail: "status=\(status.rawValue)")
            return false
        }

        if status == .notDetermined {
            let sem = DispatchSemaphore(value: 0)
            var granted = false
            AVCaptureDevice.requestAccess(for: .video) { ok in
                granted = ok
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 10.0)
            if !granted {
                return false
            }
        }

        queue.async { [weak self] in
            guard let self = self else { return }
            if !self.configured {
                self.session.beginConfiguration()
                self.session.automaticallyConfiguresApplicationAudioSession = false
                if self.session.canSetSessionPreset(.hd1280x720) {
                    self.session.sessionPreset = .hd1280x720
                }

                if let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
                   let input = try? AVCaptureDeviceInput(device: device),
                   self.session.canAddInput(input) {
                    self.session.addInput(input)
                    do {
                        try device.lockForConfiguration()
                        device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
                        device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
                        device.unlockForConfiguration()
                    } catch {
                        // Continue with default frame duration if locked
                    }
                }

                let output = AVCaptureVideoDataOutput()
                output.alwaysDiscardsLateVideoFrames = true
                output.setSampleBufferDelegate(self, queue: self.queue)
                if self.session.canAddOutput(output) {
                    self.session.addOutput(output)
                }

                self.session.commitConfiguration()
                self.configured = true
            }

            if !self.session.isRunning {
                self.session.startRunning()
                StorageManager.shared.appendEvent(type: "thermal_camera_started", detail: "1280x720@30fps no-preview")
            }
        }
        return true
    }

    func stop() {
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
                StorageManager.shared.appendEvent(type: "thermal_camera_stopped", detail: "stopped")
            }
        }
    }

    // Empty delegate to consume frames and generate realistic capture load.
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        // Intentionally empty.
    }
}
