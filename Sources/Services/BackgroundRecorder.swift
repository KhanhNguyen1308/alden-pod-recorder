import AVFoundation
import Foundation
import UIKit

/// Mode 3 long background recorder:
/// - Keeps screen awake (isIdleTimerDisabled = true) and dims brightness to minimum.
/// - Gapless 300-second rolling WAV segmentation (16 kHz Int16 mono):
///   opens the NEW file BEFORE closing the OLD file so no samples are lost.
/// - Logs ProcessInfo.processInfo.thermalState every 30 s into thermal_log.jsonl.
@MainActor
final class BackgroundRecorder: ObservableObject {
    @Published var isRecording = false
    @Published var audioMode: AudioMode = .videoRecordingRaw
    @Published var statusText = "Sẵn sàng ghi nền dài."
    @Published var segmentCount = 0
    @Published var elapsedSeconds = 0
    @Published var thermalStateText = StorageManager.thermalStateString()

    private let segmentMaxFrames: Int64 = 300 * 16000 // 300 s at 16 kHz
    private let audio = AudioEngineController()
    private let writeQueue = DispatchQueue(label: "dev.local.podrecorder.bgwrite")

    private var activeFile: AVAudioFile?
    private var activeFileURL: URL?
    private var activeFileFrames: Int64 = 0
    private var activeSessionDir: URL?
    private var activeSegmentIndex = 0
    private var previousBrightness: CGFloat?

    private var elapsedTimer: Timer?
    private var thermalTimer: Timer?

    init() {
        audio.onConvertedChunk = { [weak self] samples, _ in
            self?.enqueueSamples(samples)
        }
        audio.onInterruptionBegan = { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                self.statusText = "Đã dừng do gián đoạn âm thanh."
                self.stop()
            }
        }
        audio.onEngineConfigurationChanged = { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                StorageManager.shared.appendEvent(
                    type: "bg_engine_config_change",
                    detail: "segment=\(self.activeSegmentIndex)"
                )
            }
        }
    }

    func start() async {
        guard !isRecording else { return }
        let granted = await AudioEngineController.requestRecordPermission()
        guard granted else {
            statusText = "Chưa được cấp quyền micro."
            return
        }

        let sessionId = StorageManager.defaultSessionId(prefix: "bg")
        let dir = StorageManager.shared.backgroundSessionDirectory(sessionId: sessionId)

        do {
            _ = try await audio.configureAndStart(mode: audioMode)
        } catch {
            statusText = "Lỗi khởi tạo audio engine: \(error.localizedDescription)"
            return
        }

        previousBrightness = UIScreen.main.brightness
        UIApplication.shared.isIdleTimerDisabled = true
        UIScreen.main.brightness = 0.01

        let firstOpened = writeQueue.sync { () -> Bool in
            self.activeSessionDir = dir
            self.activeSegmentIndex = 1
            let firstURL = self.segmentURL(dir: dir, index: 1)
            guard let newFile = self.openNewSegmentFile(url: firstURL) else {
                return false
            }
            self.activeFile = newFile
            self.activeFileURL = firstURL
            self.activeFileFrames = 0
            return true
        }

        guard firstOpened else {
            restoreScreen()
            audio.stopAndTeardown()
            statusText = "Không mở được tệp ghi âm đầu tiên."
            return
        }

        isRecording = true
        segmentCount = 1
        elapsedSeconds = 0
        thermalStateText = StorageManager.thermalStateString()
        statusText = "Đang ghi nền • đoạn 1"

        logThermalSnapshot(segmentIndex: 1)

        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, self.isRecording else { return }
                self.elapsedSeconds += 1
            }
        }

        thermalTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, self.isRecording else { return }
                self.logThermalSnapshot(segmentIndex: self.segmentCount)
            }
        }
    }

    func stop() {
        guard isRecording || activeFile != nil else { return }
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        thermalTimer?.invalidate()
        thermalTimer = nil

        audio.stopAndTeardown()

        writeQueue.sync {
            if let oldURL = self.activeFileURL {
                self.activeFile = nil
                let ok = StorageManager.verifyWavFormat(url: oldURL)
                StorageManager.shared.appendEvent(
                    type: "bg_segment_closed",
                    detail: "file=\(oldURL.lastPathComponent) wav_format_ok=\(ok)"
                )
            }
            self.activeFileURL = nil
            self.activeFileFrames = 0
            self.activeSessionDir = nil
        }

        restoreScreen()
        isRecording = false
        statusText = "Đã dừng ghi nền. Tệp nằm trong Tệp → ALDENPodRecorder/background/."
    }

    private func restoreScreen() {
        UIApplication.shared.isIdleTimerDisabled = false
        if let prev = previousBrightness {
            UIScreen.main.brightness = prev
            previousBrightness = nil
        }
    }

    private func logThermalSnapshot(segmentIndex: Int) {
        let state = StorageManager.thermalStateString()
        let route = audio.currentRouteInfo
        thermalStateText = state
        StorageManager.shared.appendThermal(
            ThermalLogEntry(
                timestamp: StorageManager.isoTimestamp(),
                thermal_state: state,
                mic_actual: route.micActual,
                orientation_actual: route.orientationActual,
                segment_index: segmentIndex
            )
        )
    }

    nonisolated private func segmentURL(dir: URL, index: Int) -> URL {
        dir.appendingPathComponent(String(format: "seg_%04d.wav", index))
    }

    nonisolated private func openNewSegmentFile(url: URL) -> AVAudioFile? {
        let fmt = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16000.0,
            channels: 1,
            interleaved: true
        )!
        return try? AVAudioFile(
            forWriting: url,
            settings: fmt.settings,
            commonFormat: .pcmFormatInt16,
            interleaved: true
        )
    }

    nonisolated private func enqueueSamples(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        let targetFormat = audio.targetFormat

        writeQueue.async { [weak self] in
            guard let self = self,
                  let dir = self.activeSessionDir,
                  self.activeFile != nil else {
                return
            }

            var offset = 0
            while offset < samples.count {
                let remainingInSeg = Int(max(0, self.segmentMaxFrames - self.activeFileFrames))
                if remainingInSeg == 0 {
                    // Rotate gaplessly: OPEN new file FIRST, swap reference, THEN close old file.
                    let nextIndex = self.activeSegmentIndex + 1
                    let nextURL = self.segmentURL(dir: dir, index: nextIndex)
                    guard let newFile = self.openNewSegmentFile(url: nextURL) else {
                        break
                    }
                    let oldURL = self.activeFileURL
                    // Swap active file immediately before closing old file.
                    self.activeFile = newFile
                    self.activeFileURL = nextURL
                    self.activeFileFrames = 0
                    self.activeSegmentIndex = nextIndex

                    if let closedURL = oldURL {
                        let ok = StorageManager.verifyWavFormat(url: closedURL)
                        StorageManager.shared.appendEvent(
                            type: "bg_segment_rotated",
                            detail: "closed=\(closedURL.lastPathComponent) wav_format_ok=\(ok) next=\(nextURL.lastPathComponent)"
                        )
                    }

                    DispatchQueue.main.async {
                        self.segmentCount = nextIndex
                        self.statusText = "Đang ghi nền • đoạn \(nextIndex)"
                    }
                    continue
                }

                let chunkCount = min(remainingInSeg, samples.count - offset)
                guard let buf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: AVAudioFrameCount(chunkCount)),
                      let dst = buf.int16ChannelData?[0] else {
                    break
                }
                buf.frameLength = AVAudioFrameCount(chunkCount)
                samples.withUnsafeBufferPointer { srcPtr in
                    if let base = srcPtr.baseAddress {
                        dst.update(from: base.advanced(by: offset), count: chunkCount)
                    }
                }
                do {
                    try self.activeFile?.write(from: buf)
                    self.activeFileFrames += Int64(chunkCount)
                } catch {
                    break
                }
                offset += chunkCount
            }
        }
    }
}
