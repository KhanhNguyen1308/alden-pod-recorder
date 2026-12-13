import AVFoundation
import CoreMedia
import Foundation
import QuartzCore
import simd
import UIKit

/// Captures 4:3 rear camera calibration video (Wide 1x / Ultra-Wide 0.5x)
/// with optional focus/exposure/WB lock, video stabilization disabled, and
/// exports camera intrinsic matrix K (`cameraIntrinsicData`) JSON metadata.
final class DepthCalibrationRecorder: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()

    @Published var isSessionRunning = false
    @Published var isRecording = false
    @Published var selectedLens: RearCameraLens = .wide
    @Published var lockFocus = true
    @Published var targetLensPosition: Float = 0.5
    @Published var lockExposureAndWB = true
    @Published var sceneDistanceTag = "0.2m-3.0m"
    @Published var notes = ""
    @Published var resolutionText = "-"
    @Published var intrinsicsSupported = false
    @Published var liveFx: Float?
    @Published var liveFy: Float?
    @Published var liveCx: Float?
    @Published var liveCy: Float?
    @Published var elapsedSeconds = 0
    @Published var framesRecorded = 0
    @Published var statusText = "Sẵn sàng xem trước camera sau 4:3."
    @Published var lastSavedFolder = ""

    private let captureQueue = DispatchQueue(label: "dev.local.podrecorder.depthcalib")
    private var currentDevice: AVCaptureDevice?
    private var currentInput: AVCaptureDeviceInput?
    private var videoOutput: AVCaptureVideoDataOutput?
    private var bgObserver: NSObjectProtocol?

    private var assetWriter: AVAssetWriter?
    private var writerInput: AVAssetWriterInput?
    private var writerStarted = false
    private var firstSampleTime: CMTime = .invalid
    private var lastSampleTime: CMTime = .invalid
    private var activeSessionDir: URL?
    private var activeSessionId = ""
    private var activeWidth = 0
    private var activeHeight = 0
    private var activeLens: RearCameraLens = .wide
    private var activeFocusLocked = false
    private var activeLockedLensPos: Float = 0.0
    private var activeExposureLocked = false
    private var activeWBLocked = false
    private var activeStabilizationOff = false
    private var activeIntrinsicSupported = false
    private var activeIntrinsicEnabled = false
    private var activeDistanceTag = ""
    private var activeNotes = ""
    private var recordingFrameCount = 0
    private var recordedSamples: [CameraIntrinsicSnapshot] = []
    private var recordingTimer: Timer?
    private var recordingStartWall: Date?
    private var lastLiveHudUpdate: CFTimeInterval = 0

    override init() {
        super.init()
        bgObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            if self.isRecording {
                self.stopRecording()
            }
            self.stopPreview()
        }
    }

    deinit {
        if let obs = bgObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        recordingTimer?.invalidate()
        if session.isRunning {
            session.stopRunning()
        }
    }

    func startPreview() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .denied || status == .restricted {
            DispatchQueue.main.async {
                self.statusText = "Chưa có quyền Camera. Vào Cài đặt để cấp quyền."
            }
            return
        }
        if status == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self = self else { return }
                if granted {
                    self.configureAndStart(lens: self.selectedLens)
                } else {
                    DispatchQueue.main.async {
                        self.statusText = "Người dùng từ chối quyền Camera."
                    }
                }
            }
            return
        }
        configureAndStart(lens: selectedLens)
    }

    func stopPreview() {
        captureQueue.async { [weak self] in
            guard let self = self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
            DispatchQueue.main.async {
                self.isSessionRunning = false
            }
        }
    }

    func switchLens(to lens: RearCameraLens) {
        selectedLens = lens
        if !isRecording {
            configureAndStart(lens: lens)
        }
    }

    func applyCameraLocks() {
        let wantFocusLock = lockFocus
        let lensPos = min(max(targetLensPosition, 0.0), 1.0)
        let wantExpWBLock = lockExposureAndWB
        captureQueue.async { [weak self] in
            guard let self = self, let device = self.currentDevice else { return }
            self.applyLocks(on: device, lockFocus: wantFocusLock, lensPosition: lensPos, lockExpWB: wantExpWBLock)
        }
    }

    func startRecording() {
        guard !isRecording else { return }
        let sessionId = StorageManager.defaultSessionId(prefix: "calib_\(selectedLens.rawValue)")
        let dir = StorageManager.shared.depthCalibrationSessionDirectory(sessionId: sessionId)
        let videoURL = dir.appendingPathComponent("calibration.mov")
        let snapLens = selectedLens
        let snapFocusLock = lockFocus
        let snapLensPos = min(max(targetLensPosition, 0.0), 1.0)
        let snapExpWBLock = lockExposureAndWB
        let snapDistTag = sceneDistanceTag
        let snapNotes = notes

        captureQueue.async { [weak self] in
            guard let self = self else { return }
            guard let device = self.currentDevice else {
                DispatchQueue.main.async {
                    self.statusText = "Không tìm thấy camera sau đang hoạt động."
                }
                return
            }
            if !self.session.isRunning {
                self.session.startRunning()
            }

            let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
            let width = Int(dims.width)
            let height = Int(dims.height)
            guard width > 0 && height > 0 else { return }

            self.applyLocks(on: device, lockFocus: snapFocusLock, lensPosition: snapLensPos, lockExpWB: snapExpWBLock)

            do {
                try? FileManager.default.removeItem(at: videoURL)
                let writer = try AVAssetWriter(outputURL: videoURL, fileType: .mov)
                let settings: [String: Any] = [
                    AVVideoCodecKey: AVVideoCodecType.h264,
                    AVVideoWidthKey: width,
                    AVVideoHeightKey: height,
                    AVVideoCompressionPropertiesKey: [
                        AVVideoAverageBitRateKey: 12_000_000
                    ]
                ]
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
                input.expectsMediaDataInRealTime = true
                if writer.canAdd(input) {
                    writer.add(input)
                }

                self.assetWriter = writer
                self.writerInput = input
                self.writerStarted = false
                self.firstSampleTime = .invalid
                self.lastSampleTime = .invalid
                self.activeSessionDir = dir
                self.activeSessionId = sessionId
                self.activeWidth = width
                self.activeHeight = height
                self.activeLens = snapLens
                self.activeFocusLocked = (device.focusMode == .locked)
                self.activeLockedLensPos = device.lensPosition
                self.activeExposureLocked = (device.exposureMode == .locked)
                self.activeWBLocked = (device.whiteBalanceMode == .locked)
                self.activeDistanceTag = snapDistTag
                self.activeNotes = snapNotes
                self.recordingFrameCount = 0
                self.recordedSamples = []

                if let conn = self.videoOutput?.connection(with: .video) {
                    self.activeStabilizationOff = (conn.activeVideoStabilizationMode == .off)
                    self.activeIntrinsicSupported = conn.isCameraIntrinsicMatrixDeliverySupported
                    self.activeIntrinsicEnabled = conn.isCameraIntrinsicMatrixDeliveryEnabled
                } else {
                    self.activeStabilizationOff = false
                    self.activeIntrinsicSupported = false
                    self.activeIntrinsicEnabled = false
                }

                StorageManager.shared.appendEvent(
                    type: "depth_calib_started",
                    detail: "\(sessionId) \(width)x\(height) lens=\(snapLens.rawValue) intrinsics=\(self.activeIntrinsicEnabled)"
                )

                DispatchQueue.main.async {
                    self.isRecording = true
                    self.framesRecorded = 0
                    self.elapsedSeconds = 0
                    self.recordingStartWall = Date()
                    self.statusText = "Đang quay hiệu chuẩn 4:3 (\(width)x\(height))..."
                    self.recordingTimer?.invalidate()
                    self.recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                        guard let self = self, let start = self.recordingStartWall else { return }
                        self.elapsedSeconds = Int(Date().timeIntervalSince(start))
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self.statusText = "Không thể khởi tạo ghi video: \(error.localizedDescription)"
                }
            }
        }
    }

    func stopRecording() {
        captureQueue.async { [weak self] in
            guard let self = self else { return }
            guard let writer = self.assetWriter, let input = self.writerInput, let dir = self.activeSessionDir else {
                DispatchQueue.main.async {
                    self.isRecording = false
                    self.recordingTimer?.invalidate()
                }
                return
            }

            let sessionId = self.activeSessionId
            let width = self.activeWidth
            let height = self.activeHeight
            let lensRaw = self.activeLens.rawValue
            let focusLocked = self.activeFocusLocked
            let lockedPos = self.activeLockedLensPos
            let expLocked = self.activeExposureLocked
            let wbLocked = self.activeWBLocked
            let stabOff = self.activeStabilizationOff
            let intrSupp = self.activeIntrinsicSupported
            let intrEn = self.activeIntrinsicEnabled
            let distTag = self.activeDistanceTag
            let notesText = self.activeNotes
            let totalFrames = self.recordingFrameCount
            let samples = self.recordedSamples
            let durationSec: Double
            if self.firstSampleTime.isValid && self.lastSampleTime.isValid {
                durationSec = max(0.0, CMTimeGetSeconds(CMTimeSubtract(self.lastSampleTime, self.firstSampleTime)))
            } else {
                durationSec = 0.0
            }

            self.assetWriter = nil
            self.writerInput = nil
            self.writerStarted = false
            self.activeSessionDir = nil

            let avgMatrix = Self.averageIntrinsicMatrix(samples: samples)
            let metadata = DepthCalibrationMetadata(
                session_id: sessionId,
                timestamp_utc: StorageManager.isoTimestamp(),
                device_model: UIDevice.current.model,
                lens_type: lensRaw,
                aspect_ratio: "4:3",
                video_file: "calibration.mov",
                video_width: width,
                video_height: height,
                target_fps: 30,
                focus_locked: focusLocked,
                locked_lens_position: lockedPos,
                exposure_locked: expLocked,
                white_balance_locked: wbLocked,
                video_stabilization_off: stabOff,
                intrinsic_delivery_supported: intrSupp,
                intrinsic_delivery_enabled: intrEn,
                frames_recorded: totalFrames,
                intrinsic_samples_count: samples.count,
                duration_sec: (durationSec * 1000.0).rounded() / 1000.0,
                scene_distance_tag: distTag,
                notes: notesText,
                intrinsic_matrix_avg_row_major: avgMatrix,
                intrinsic_samples: samples
            )

            let jsonURL = dir.appendingPathComponent("intrinsics.json")
            StorageManager.shared.saveDepthCalibrationMetadata(metadata, to: jsonURL)
            StorageManager.shared.appendEvent(
                type: "depth_calib_saved",
                detail: "\(sessionId) frames=\(totalFrames) intrinsics=\(samples.count)"
            )

            let finishHandler = {
                let relFolder = StorageManager.shared.relativePath(for: dir)
                DispatchQueue.main.async {
                    self.recordingTimer?.invalidate()
                    self.recordingTimer = nil
                    self.isRecording = false
                    self.lastSavedFolder = relFolder
                    self.statusText = "Đã lưu \(totalFrames) frame (\(samples.count) mẫu K) tại \(relFolder)"
                }
            }

            if writer.status == .writing {
                input.markAsFinished()
                writer.finishWriting {
                    finishHandler()
                }
            } else {
                finishHandler()
            }
        }
    }

    private func configureAndStart(lens: RearCameraLens) {
        let wantFocusLock = lockFocus
        let lensPos = min(max(targetLensPosition, 0.0), 1.0)
        let wantExpWBLock = lockExposureAndWB

        captureQueue.async { [weak self] in
            guard let self = self else { return }
            self.session.beginConfiguration()
            self.session.automaticallyConfiguresApplicationAudioSession = false

            if let existing = self.currentInput {
                self.session.removeInput(existing)
                self.currentInput = nil
            }

            let preferred = AVCaptureDevice.default(lens.deviceType, for: .video, position: .back)
            let fallback = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
            guard let device = preferred ?? fallback else {
                self.session.commitConfiguration()
                DispatchQueue.main.async {
                    self.statusText = "Không tìm thấy camera sau phù hợp."
                }
                return
            }

            let actualLens: RearCameraLens = (device.deviceType == .builtInUltraWideCamera) ? .ultraWide : .wide

            do {
                let input = try AVCaptureDeviceInput(device: device)
                if self.session.canAddInput(input) {
                    self.session.addInput(input)
                    self.currentInput = input
                    self.currentDevice = device
                }
            } catch {
                self.session.commitConfiguration()
                DispatchQueue.main.async {
                    self.statusText = "Lỗi mở camera: \(error.localizedDescription)"
                }
                return
            }

            self.selectBest4by3Format(on: device)
            self.applyLocks(on: device, lockFocus: wantFocusLock, lensPosition: lensPos, lockExpWB: wantExpWBLock)

            if self.videoOutput == nil {
                let out = AVCaptureVideoDataOutput()
                out.alwaysDiscardsLateVideoFrames = true
                out.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                ]
                out.setSampleBufferDelegate(self, queue: self.captureQueue)
                if self.session.canAddOutput(out) {
                    self.session.addOutput(out)
                    self.videoOutput = out
                }
            }

            var supported = false
            if let conn = self.videoOutput?.connection(with: .video) {
                if conn.isVideoStabilizationSupported {
                    conn.preferredVideoStabilizationMode = .off
                }
                if conn.isVideoOrientationSupported {
                    conn.videoOrientation = .portrait
                }
                supported = conn.isCameraIntrinsicMatrixDeliverySupported
                if supported {
                    conn.isCameraIntrinsicMatrixDeliveryEnabled = true
                }
            }

            self.session.commitConfiguration()

            let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
            let resStr = "\(dims.width)x\(dims.height) (4:3)"

            if !self.session.isRunning {
                self.session.startRunning()
            }

            DispatchQueue.main.async {
                self.selectedLens = actualLens
                self.resolutionText = resStr
                self.intrinsicsSupported = supported
                self.isSessionRunning = self.session.isRunning
                if actualLens != lens {
                    self.statusText = "Thiết bị không có ống siêu rộng; đã chuyển về góc rộng 1x."
                } else if supported {
                    self.statusText = "Sẵn sàng • Hỗ trợ cameraIntrinsicData (K)"
                } else {
                    self.statusText = "Sẵn sàng • Thiết bị không trả K trực tiếp qua AVCapture"
                }
            }
        }
    }

    private func selectBest4by3Format(on device: AVCaptureDevice) {
        let targetPairs: [(Int32, Int32)] = [(1440, 1080), (1280, 960), (1920, 1440), (640, 480)]
        var candidates: [AVCaptureDevice.Format] = []
        for fmt in device.formats {
            let subType = CMFormatDescriptionGetMediaSubType(fmt.formatDescription)
            if subType != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange &&
               subType != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
                continue
            }
            let d = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
            if d.width <= 0 || d.height <= 0 { continue }
            if d.width * 3 != d.height * 4 { continue }
            let supports30 = fmt.videoSupportedFrameRateRanges.contains { r in
                r.minFrameRate <= 30.0 && r.maxFrameRate >= 30.0
            }
            if supports30 {
                candidates.append(fmt)
            }
        }

        var chosen: AVCaptureDevice.Format?
        for (tw, th) in targetPairs {
            if let hit = candidates.first(where: { f in
                let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                return d.width == tw && d.height == th
            }) {
                chosen = hit
                break
            }
        }
        if chosen == nil {
            chosen = candidates.first(where: { f in
                let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                return d.width >= 640 && d.width <= 1920
            }) ?? candidates.first
        }

        do {
            try device.lockForConfiguration()
            if let fmt = chosen {
                device.activeFormat = fmt
            }
            device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
            device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
            device.unlockForConfiguration()
        } catch {
            // Leave existing format if configuration lock fails
        }
    }

    private func applyLocks(on device: AVCaptureDevice, lockFocus: Bool, lensPosition: Float, lockExpWB: Bool) {
        do {
            try device.lockForConfiguration()
            if lockFocus {
                if device.isLockingFocusWithCustomLensPositionSupported {
                    device.setFocusModeLocked(lensPosition: lensPosition, completionHandler: nil)
                } else if device.isFocusModeSupported(.locked) {
                    device.focusMode = .locked
                }
            } else if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }

            if lockExpWB {
                if device.isExposureModeSupported(.locked) {
                    device.exposureMode = .locked
                }
                if device.isWhiteBalanceModeSupported(.locked) {
                    device.whiteBalanceMode = .locked
                }
            } else {
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
            }
            device.unlockForConfiguration()
        } catch {
            // Ignore transient lock failures
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let intrinsics = Self.extractIntrinsicMatrix(from: sampleBuffer)
        let now = CACurrentMediaTime()

        if let m = intrinsics, now - lastLiveHudUpdate > 0.2 {
            lastLiveHudUpdate = now
            let fx = m.columns.0.x
            let fy = m.columns.1.y
            let cx = m.columns.2.x
            let cy = m.columns.2.y
            DispatchQueue.main.async {
                self.liveFx = fx
                self.liveFy = fy
                self.liveCx = cx
                self.liveCy = cy
            }
        }

        guard let writer = assetWriter, let input = writerInput else { return }
        if !writerStarted {
            guard writer.startWriting() else { return }
            writer.startSession(atSourceTime: pts)
            writerStarted = true
            firstSampleTime = pts
        }
        lastSampleTime = pts

        if input.isReadyForMoreMediaData && CMSampleBufferDataIsReady(sampleBuffer) {
            if input.append(sampleBuffer) {
                recordingFrameCount += 1
                let countNow = recordingFrameCount
                // Sample intrinsics every 10 frames (~3 Hz at 30fps) to keep JSON compact
                if let m = intrinsics, (countNow == 1 || countNow % 10 == 0), let dev = currentDevice {
                    let rowMajor: [Float] = [
                        m.columns.0.x, m.columns.1.x, m.columns.2.x,
                        m.columns.0.y, m.columns.1.y, m.columns.2.y,
                        m.columns.0.z, m.columns.1.z, m.columns.2.z
                    ]
                    let relTime = max(0.0, CMTimeGetSeconds(CMTimeSubtract(pts, firstSampleTime)))
                    let snap = CameraIntrinsicSnapshot(
                        timestamp_sec: (relTime * 1000.0).rounded() / 1000.0,
                        frame_index: countNow,
                        width: activeWidth,
                        height: activeHeight,
                        intrinsic_matrix_row_major: rowMajor,
                        fx: m.columns.0.x,
                        fy: m.columns.1.y,
                        cx: m.columns.2.x,
                        cy: m.columns.2.y,
                        lens_position: dev.lensPosition,
                        iso: dev.iso,
                        exposure_duration_sec: CMTimeGetSeconds(dev.exposureDuration)
                    )
                    recordedSamples.append(snap)
                }
                if countNow % 15 == 0 {
                    DispatchQueue.main.async {
                        self.framesRecorded = countNow
                    }
                }
            }
        }
    }

    private static func extractIntrinsicMatrix(from sampleBuffer: CMSampleBuffer) -> matrix_float3x3? {
        guard let attachment = CMGetAttachment(
            sampleBuffer,
            key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,
            attachmentModeOut: nil
        ), let data = attachment as? Data else {
            return nil
        }
        guard data.count == MemoryLayout<matrix_float3x3>.size else {
            return nil
        }
        return data.withUnsafeBytes { rawBuf -> matrix_float3x3? in
            guard rawBuf.count == MemoryLayout<matrix_float3x3>.size else {
                return nil
            }
            var matrix = matrix_float3x3()
            _ = withUnsafeMutableBytes(of: &matrix) { dst in
                data.copyBytes(to: dst)
            }
            return matrix
        }
    }

    private static func averageIntrinsicMatrix(samples: [CameraIntrinsicSnapshot]) -> [Float]? {
        guard !samples.isEmpty else { return nil }
        var acc = [Double](repeating: 0.0, count: 9)
        var valid = 0
        for s in samples {
            if s.intrinsic_matrix_row_major.count == 9 {
                for i in 0..<9 {
                    acc[i] += Double(s.intrinsic_matrix_row_major[i])
                }
                valid += 1
            }
        }
        guard valid > 0 else { return nil }
        return acc.map { Float($0 / Double(valid)) }
    }
}
