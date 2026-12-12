import AVFoundation
import Foundation
import UIKit

@MainActor
final class MicTestRunner: ObservableObject {
    @Published var isRunning = false
    @Published var isFreeRecording = false
    @Published var statusText = "Sẵn sàng kiểm tra hướng micro."
    @Published var entries: [MicTestEntry] = []
    @Published var lastFreeRecordingURL: URL?
    @Published var lastFreeRecordingValid: Bool?
    @Published var useOptionalVietnameseCue = true

    private let audio = AudioEngineController()
    private let speech = SpeechCueManager()
    private var previewPlayer: AVAudioPlayer?
    private var cancelRequested = false

    private let bufferLock = NSLock()
    private var capturedSamples: [Int16] = []

    init() {
        audio.onInterruptionBegan = { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                self.cancelRequested = true
                self.statusText = "Đã dừng do gián đoạn âm thanh."
            }
        }
        audio.onEngineConfigurationChanged = { [weak self] in
            Task { @MainActor in
                self?.statusText = "Phát hiện thay đổi cấu hình audio engine."
            }
        }
    }

    func stop() {
        cancelRequested = true
        speech.stop()
        audio.onConvertedChunk = nil
        audio.stopAndTeardown()
        isRunning = false
        isFreeRecording = false
        statusText = "Đã dừng."
    }

    func runFullMicTest() async {
        guard !isRunning && !isFreeRecording else { return }
        let granted = await AudioEngineController.requestRecordPermission()
        guard granted else {
            statusText = "Chưa được cấp quyền micro."
            return
        }

        isRunning = true
        cancelRequested = false
        entries = []

        let sources = AudioEngineController.availableBuiltInMicDataSources()
        let sourceTargets: [(name: String, id: NSNumber?)] = sources.isEmpty
            ? [("default", nil)]
            : sources.map { ($0.dataSourceName, $0.dataSourceID) }

        let modes: [AudioMode] = [.voiceChatAEC, .videoRecordingRaw]

        for mode in modes {
            for target in sourceTargets {
                if cancelRequested { break }
                statusText = "Cấu hình \(mode.shortLabel) • \(target.name)..."

                do {
                    let route = try await audio.configureAndStart(mode: mode, preferredDataSourceID: target.id)
                    audio.resetRouteChangedFlag()

                    // 1 beep = camera rear tap (4.0s)
                    statusText = "\(mode.shortLabel) • \(target.name): 1 bíp → Gõ cụm camera sau 3 lần"
                    let camSamples = await measureWindow(
                        beeps: 1,
                        cueText: "Gõ nhẹ cụm camera sau ba lần",
                        durationSec: 4.0
                    )
                    if cancelRequested { break }

                    // 2 beeps = bottom edge tap (4.0s)
                    statusText = "\(mode.shortLabel) • \(target.name): 2 bíp → Gõ mép dưới 3 lần"
                    let botSamples = await measureWindow(
                        beeps: 2,
                        cueText: "Gõ nhẹ mép dưới ba lần",
                        durationSec: 4.0
                    )
                    if cancelRequested { break }

                    // 3 beeps = silence (4.0s)
                    statusText = "\(mode.shortLabel) • \(target.name): 3 bíp → Giữ im lặng"
                    let silSamples = await measureWindow(
                        beeps: 3,
                        cueText: "Giữ im lặng",
                        durationSec: 4.0
                    )
                    if cancelRequested { break }

                    let noiseFloor = Self.medianFrameRmsDbfs(samples: silSamples, frameSize: 800)
                    let camPeak = Self.medianOfTopSeparatedPeaksDbfs(samples: camSamples, count: 3, minGapSamples: 4800)
                    let botPeak = Self.medianOfTopSeparatedPeaksDbfs(samples: botSamples, count: 3, minGapSamples: 4800)
                    let delta = camPeak - botPeak

                    let camValid = (camPeak - noiseFloor) >= 20.0
                    let botValid = (botPeak - noiseFloor) >= 20.0
                    let lowSNR = !(camValid && botValid)

                    let suggestion: String
                    if lowSNR {
                        suggestion = "invalid_low_snr"
                    } else if abs(delta) >= 10.0 {
                        suggestion = delta > 0 ? "Ưu tiên hướng camera sau" : "Ưu tiên hướng mép dưới"
                    } else {
                        suggestion = "Chênh lệch nhỏ (|delta| < 10 dB)"
                    }

                    let agcNote = (mode == .voiceChatAEC)
                        ? "AGC ở Mode A có thể nén đỉnh và thu hẹp delta."
                        : "Không bật voice processing."

                    let entry = MicTestEntry(
                        id: "\(mode.rawValue)_\(target.name)",
                        mode: mode.rawValue,
                        requested_data_source: target.name,
                        mic_actual: route.micActual,
                        orientation_actual: route.orientationActual,
                        voice_processing: route.voiceProcessing,
                        peak_camera_dbfs: Self.round2(camPeak),
                        peak_bottom_dbfs: Self.round2(botPeak),
                        noise_floor_dbfs: Self.round2(noiseFloor),
                        delta_db: Self.round2(delta),
                        camera_valid: camValid,
                        bottom_valid: botValid,
                        invalid_low_snr: lowSNR,
                        suggestion: suggestion,
                        agc_note: agcNote,
                        route_changed: audio.routeChangedDuringTake
                    )
                    entries.append(entry)
                } catch {
                    statusText = "Lỗi \(mode.shortLabel) • \(target.name): \(error.localizedDescription)"
                }
            }
            if cancelRequested { break }
        }

        audio.onConvertedChunk = nil
        audio.stopAndTeardown()

        if !entries.isEmpty {
            let report = MicTestReport(
                timestamp: StorageManager.isoTimestamp(),
                device_model: UIDevice.current.model,
                entries: entries,
                general_note: "Luôn kiểm tra cả hai giá trị peak; AGC ở voiceChat_aec có thể thu hẹp delta."
            )
            StorageManager.shared.saveMicTestReport(report)
            statusText = cancelRequested
                ? "Đã dừng giữa chừng (đã lưu \(entries.count) kết quả)."
                : "Hoàn tất! Đã lưu mic_test_report.json (\(entries.count) tổ hợp)."
        }

        isRunning = false
    }

    func recordFree20Seconds(mode: AudioMode) async {
        guard !isRunning && !isFreeRecording else { return }
        let granted = await AudioEngineController.requestRecordPermission()
        guard granted else {
            statusText = "Chưa được cấp quyền micro."
            return
        }

        isFreeRecording = true
        cancelRequested = false
        statusText = "Chuẩn bị ghi tự do 20 giây (\(mode.shortLabel))..."

        do {
            _ = try await audio.configureAndStart(mode: mode)
            await audio.playBeepSequence(count: 1, frequency: 440, durationMs: 150)
            try? await Task.sleep(nanoseconds: 250_000_000)

            bufferLock.lock()
            capturedSamples = []
            bufferLock.unlock()

            audio.onConvertedChunk = { [weak self] samples, _ in
                guard let self = self else { return }
                self.bufferLock.lock()
                self.capturedSamples.append(contentsOf: samples)
                self.bufferLock.unlock()
            }

            for remaining in stride(from: 20, through: 1, by: -1) {
                if cancelRequested { break }
                statusText = "Đang ghi tự do... còn \(remaining) giây"
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }

            audio.onConvertedChunk = nil
            await audio.playBeepSequence(count: 1, frequency: 880, durationMs: 150)
            audio.stopAndTeardown()

            bufferLock.lock()
            let finalSamples = capturedSamples
            capturedSamples = []
            bufferLock.unlock()

            let url = StorageManager.shared.micTestURL
                .appendingPathComponent("free_20s_\(mode.rawValue)_\(Int(Date().timeIntervalSince1970)).wav")
            let ok = try audio.writeInt16SamplesToWav(samples: finalSamples, url: url)
            lastFreeRecordingURL = url
            lastFreeRecordingValid = ok
            statusText = ok
                ? "Đã lưu ghi 20s (\(url.lastPathComponent)) • wav_format_ok=true"
                : "Cảnh báo: tệp ghi 20s không đạt chuẩn WAV 16kHz Int16 mono."
        } catch {
            audio.onConvertedChunk = nil
            audio.stopAndTeardown()
            statusText = "Lỗi ghi 20s: \(error.localizedDescription)"
        }

        isFreeRecording = false
    }

    func playLastFreeRecording() {
        guard let url = lastFreeRecordingURL else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
            previewPlayer = try AVAudioPlayer(contentsOf: url)
            previewPlayer?.play()
            statusText = "Đang phát lại: \(url.lastPathComponent)"
        } catch {
            statusText = "Không phát lại được: \(error.localizedDescription)"
        }
    }

    private func measureWindow(beeps: Int, cueText: String, durationSec: Double) async -> [Int16] {
        await audio.playBeepSequence(count: beeps, frequency: 440, durationMs: 150, gapMs: 150)
        if useOptionalVietnameseCue && speech.hasVietnameseVoice {
            await speech.speakIfVietnameseAvailable(cueText)
        }
        try? await Task.sleep(nanoseconds: 400_000_000)

        bufferLock.lock()
        capturedSamples = []
        bufferLock.unlock()

        audio.onConvertedChunk = { [weak self] samples, _ in
            guard let self = self else { return }
            self.bufferLock.lock()
            self.capturedSamples.append(contentsOf: samples)
            self.bufferLock.unlock()
        }

        let ns = UInt64(durationSec * 1_000_000_000.0)
        try? await Task.sleep(nanoseconds: ns)
        audio.onConvertedChunk = nil

        bufferLock.lock()
        let out = capturedSamples
        capturedSamples = []
        bufferLock.unlock()
        return out
    }

    static func medianFrameRmsDbfs(samples: [Int16], frameSize: Int) -> Double {
        guard samples.count >= frameSize else {
            return AudioEngineController.computeStats(samples: samples).rmsDbfs
        }
        var values: [Double] = []
        var offset = 0
        while offset + frameSize <= samples.count {
            let slice = Array(samples[offset..<(offset + frameSize)])
            values.append(AudioEngineController.computeStats(samples: slice).rmsDbfs)
            offset += frameSize
        }
        return median(values)
    }

    static func medianOfTopSeparatedPeaksDbfs(samples: [Int16], count: Int, minGapSamples: Int) -> Double {
        guard !samples.isEmpty else { return -96.0 }
        let frameSize = 800 // 50 ms at 16 kHz
        var framePeaks: [(index: Int, dbfs: Double)] = []
        var offset = 0
        while offset < samples.count {
            let end = min(offset + frameSize, samples.count)
            let slice = Array(samples[offset..<end])
            framePeaks.append((offset, AudioEngineController.computeStats(samples: slice).peakDbfs))
            offset = end
        }
        let sorted = framePeaks.sorted { $0.dbfs > $1.dbfs }
        var picked: [(index: Int, dbfs: Double)] = []
        for cand in sorted {
            if picked.allSatisfy({ abs($0.index - cand.index) >= minGapSamples }) {
                picked.append(cand)
                if picked.count >= count { break }
            }
        }
        guard !picked.isEmpty else { return -96.0 }
        return median(picked.map { $0.dbfs })
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return -96.0 }
        let s = values.sorted()
        let mid = s.count / 2
        if s.count % 2 == 1 {
            return s[mid]
        }
        return (s[mid - 1] + s[mid]) / 2.0
    }

    private static func round2(_ value: Double) -> Double {
        (value * 100.0).rounded() / 100.0
    }
}
