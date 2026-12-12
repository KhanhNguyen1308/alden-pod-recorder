import AVFoundation
import Foundation

@MainActor
final class ScriptSessionRunner: ObservableObject {
    @Published var prompts: [PromptItem] = DefaultPrompts.items
    @Published var isRunning = false
    @Published var statusText = "Sẵn sàng thu kịch bản."
    @Published var errorMessage: String?
    @Published var currentIndex = 0
    @Published var totalTakesSaved = 0
    @Published var rejectedCount = 0
    @Published var currentPromptText = ""
    @Published var canMarkLastTakeBad = false

    private let audio = AudioEngineController()
    private let speech = SpeechCueManager()
    private let thermalCamera = ThermalCameraLoad()
    private let volumeObserver = VolumeButtonObserver()

    private var cancelRequested = false
    private var retakeRequested = false
    private var configChangeHit = false
    private var activeConfig: SessionConfig?

    private var lastTakeURL: URL?
    private var lastTakeEntry: ManifestEntry?
    private var lastTakePrompt: PromptItem?

    private let captureLock = NSLock()
    private var chunkHandler: (([Int16], AudioChunkStats) -> Void)?

    init() {
        audio.onConvertedChunk = { [weak self] samples, stats in
            guard let self = self else { return }
            self.captureLock.lock()
            let handler = self.chunkHandler
            self.captureLock.unlock()
            handler?(samples, stats)
        }
        audio.onInterruptionBegan = { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                self.cancelRequested = true
                self.statusText = "Đã dừng phiên do gián đoạn âm thanh."
            }
        }
        audio.onEngineConfigurationChanged = { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                self.configChangeHit = true
                self.audio.routeChangedDuringTake = true
                self.statusText = "Cấu hình audio thay đổi — sẽ dựng lại engine."
            }
        }
        volumeObserver.onVolumeRetake = { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                if self.isRunning && self.canMarkLastTakeBad {
                    self.retakeRequested = true
                    self.statusText = "Phím âm lượng: đánh dấu hỏng & thu lại câu trước."
                }
            }
        }
    }

    func importScript(url: URL) {
        do {
            let parsed = try DefaultPrompts.parseScript(from: url)
            if parsed.isEmpty {
                errorMessage = "Tệp không chứa dòng kịch bản hợp lệ."
            } else {
                prompts = parsed
                errorMessage = nil
                statusText = "Đã nạp \(parsed.count) câu từ \(url.lastPathComponent)."
            }
        } catch {
            errorMessage = "Không đọc được tệp kịch bản: \(error.localizedDescription)"
        }
    }

    func resetToDefaultPrompts() {
        prompts = DefaultPrompts.items
        errorMessage = nil
        statusText = "Đã khôi phục 20 câu mặc định trung tính."
    }

    func markLastTakeBadAndRetake() {
        guard canMarkLastTakeBad else { return }
        retakeRequested = true
        statusText = "Đã yêu cầu đánh dấu hỏng & thu lại take trước."
    }

    func stop() {
        cancelRequested = true
        volumeObserver.stop()
        thermalCamera.stop()
        speech.stop()
        setChunkHandler(nil)
        audio.stopAndTeardown()
        isRunning = false
        canMarkLastTakeBad = false
        statusText = "Đã dừng phiên thu."
    }

    func startSession(config: SessionConfig) async {
        guard !isRunning else { return }
        errorMessage = nil

        // Strict split_registry.json check: BLOCK if any template_id belongs to the opposite split.
        let templateIds = prompts.map { $0.templateId }
        let conflicts = StorageManager.shared.findSplitConflicts(templateIds: templateIds, targetSplit: config.split)
        if !conflicts.isEmpty {
            let summary = conflicts.prefix(5).map { "\($0.0) (đang ở \($0.1))" }.joined(separator: ", ")
            errorMessage = "BỊ CHẶN do xung đột split_registry.json: \(summary). Không được trộn template_id giữa train và test."
            statusText = "Không thể bắt đầu do xung đột split."
            return
        }

        let granted = await AudioEngineController.requestRecordPermission()
        guard granted else {
            errorMessage = "Chưa được cấp quyền micro."
            return
        }

        StorageManager.shared.registerTemplates(templateIds: templateIds, split: config.split)

        isRunning = true
        cancelRequested = false
        retakeRequested = false
        configChangeHit = false
        activeConfig = config
        currentIndex = 0
        totalTakesSaved = 0
        rejectedCount = 0
        canMarkLastTakeBad = false
        lastTakeURL = nil
        lastTakeEntry = nil
        lastTakePrompt = nil

        if config.enableThermalCamera {
            _ = thermalCamera.start()
        }
        if config.enableVolumeButtonRetake {
            volumeObserver.start()
        }

        do {
            _ = try await audio.configureAndStart(mode: config.audioMode)
        } catch {
            errorMessage = "Lỗi khởi tạo audio engine: \(error.localizedDescription)"
            stop()
            return
        }

        var mainQueue = prompts
        var retryQueue: [PromptItem] = []
        var isRetryPass = false
        var idx = 0

        while !cancelRequested {
            if idx >= mainQueue.count {
                if !isRetryPass && !retryQueue.isEmpty {
                    isRetryPass = true
                    mainQueue = retryQueue
                    retryQueue = []
                    idx = 0
                    statusText = "Thu lại \(mainQueue.count) câu không phát hiện giọng nói..."
                } else {
                    break
                }
            }

            let prompt = mainQueue[idx]
            currentIndex = idx + 1
            currentPromptText = prompt.text

            if configChangeHit {
                configChangeHit = false
                statusText = "Dựng lại audio engine sau thay đổi cấu hình..."
                do {
                    _ = try await audio.configureAndStart(mode: config.audioMode)
                } catch {
                    errorMessage = "Không dựng lại được audio engine: \(error.localizedDescription)"
                    break
                }
            }

            // 1. Announce prompt number (beep code or optional vi-VN), wait + 0.4s, then start beep (440 Hz, 150 ms).
            volumeObserver.setAcceptingEvents(false)
            audio.resetRouteChangedFlag()
            statusText = "Câu \(idx + 1)/\(mainQueue.count) [\(prompt.promptId)]: chuẩn bị..."
            if speech.hasVietnameseVoice {
                await speech.speakIfVietnameseAvailable("Câu \(idx + 1)")
            } else {
                let codeCount = ((idx % 3) + 1)
                await audio.playBeepSequence(count: codeCount, frequency: 660, durationMs: 90, gapMs: 90)
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
            if cancelRequested { break }
            await audio.playBeepSequence(count: 1, frequency: 440, durationMs: 150)

            // 2. Calibrate noise floor for 1.0 s immediately before take.
            statusText = "Câu \(idx + 1)/\(mainQueue.count): hiệu chỉnh nền ồn (1s)..."
            let calSamples = await captureFixedDuration(seconds: 1.0)
            let noiseFloor = MicTestRunner.medianFrameRmsDbfs(samples: calSamples, frameSize: 800)
            let thresholdDb = noiseFloor + config.speechThresholdOffsetDb

            // 3. Continuous ring pre-roll (0.3s) + VAD capture (min speech 0.3s, trailing silence 1.0s, max 10.0s, post-roll 0.3s).
            statusText = "Câu \(idx + 1)/\(mainQueue.count): đang lắng nghe..."
            let capture = await captureSpeechTake(
                thresholdDb: thresholdDb,
                preRollSamples: 4800,
                postRollSamples: 4800,
                minSpeechSec: 0.3,
                trailingSilenceSec: 1.0,
                maxDurationSec: 10.0
            )
            if cancelRequested { break }

            let route = audio.currentRouteInfo
            let stats = AudioEngineController.computeStats(samples: capture.samples)
            let durationSec = Double(capture.samples.count) / AudioEngineController.targetSampleRate
            let sessionDir = StorageManager.shared.sessionAudioDirectory(sessionId: config.sessionId)
            let stamp = Int(Date().timeIntervalSince1970 * 1000)
            let fileName = "\(config.sessionId)_\(prompt.templateId)_\(prompt.promptId)_\(stamp).wav"

            let didSpeech = capture.hasSpeech
            let targetURL = didSpeech
                ? sessionDir.appendingPathComponent(fileName)
                : StorageManager.shared.rejectedURL.appendingPathComponent(fileName)

            var wavFormatOK = false
            do {
                wavFormatOK = try audio.writeInt16SamplesToWav(samples: capture.samples, url: targetURL)
            } catch {
                wavFormatOK = false
            }

            var rejected = !didSpeech
            var reason: String? = didSpeech ? nil : "no_speech"
            var finalURL = targetURL

            if !rejected && !wavFormatOK {
                rejected = true
                reason = "bad_wav_format"
                if let moved = StorageManager.shared.moveToRejected(fileURL: targetURL) {
                    finalURL = moved
                }
            }

            let entry = ManifestEntry(
                wav: StorageManager.shared.relativePath(for: finalURL),
                text: prompt.text,
                prompt_id: prompt.promptId,
                template_id: prompt.templateId,
                session_id: config.sessionId,
                split: config.split.rawValue,
                distance: config.distance,
                fan_state: config.fanState,
                speaker_id: config.speakerId,
                audio_mode: config.audioMode.rawValue,
                mic_actual: route.micActual,
                orientation_actual: route.orientationActual,
                voice_processing: route.voiceProcessing,
                thermal_state: StorageManager.thermalStateString(),
                noise_floor_dbfs: Self.round2(noiseFloor),
                rms_dbfs: Self.round2(stats.rmsDbfs),
                peak_dbfs: Self.round2(stats.peakDbfs),
                clipped: stats.clipped,
                route_changed: audio.routeChangedDuringTake || configChangeHit,
                duration_sec: Self.round2(durationSec),
                timestamp: StorageManager.isoTimestamp(),
                rejected: rejected,
                reason: reason,
                wav_format_ok: wavFormatOK
            )
            StorageManager.shared.appendManifest(entry)

            if rejected {
                rejectedCount += 1
                if reason == "no_speech" && !isRetryPass {
                    retryQueue.append(prompt)
                }
                canMarkLastTakeBad = false
                lastTakeURL = nil
                lastTakeEntry = nil
                lastTakePrompt = nil
                await audio.playBeepSequence(count: 2, frequency: 320, durationMs: 120, gapMs: 100)
                statusText = "Câu \(prompt.promptId) bị từ chối (\(reason ?? "unknown"))."
                idx += 1
                continue
            }

            totalTakesSaved += 1
            lastTakeURL = finalURL
            lastTakeEntry = entry
            lastTakePrompt = prompt
            canMarkLastTakeBad = true

            // 5. Confirmation beep (880 Hz, 150 ms).
            await audio.playBeepSequence(count: 1, frequency: 880, durationMs: 150)

            // Inter-take window (1.5s) where volume button or on-screen button can reject & retake.
            retakeRequested = false
            volumeObserver.setAcceptingEvents(true)
            statusText = "Đã lưu \(prompt.promptId). Chờ 1.5s (bấm Đánh dấu hỏng / phím âm lượng nếu muốn thu lại)..."
            let steps = 15
            for _ in 0..<steps {
                if cancelRequested || retakeRequested { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            volumeObserver.setAcceptingEvents(false)

            if retakeRequested {
                retakeRequested = false
                rejectPreviousTakeAsUserRetake()
                // Repeat the same prompt index immediately
                continue
            }

            idx += 1
        }

        volumeObserver.stop()
        thermalCamera.stop()
        setChunkHandler(nil)
        audio.stopAndTeardown()
        isRunning = false
        canMarkLastTakeBad = false

        if !cancelRequested {
            statusText = "Hoàn tất phiên! Đã lưu \(totalTakesSaved) take, từ chối \(rejectedCount)."
        }
    }

    private func rejectPreviousTakeAsUserRetake() {
        guard let prevURL = lastTakeURL, let prevEntry = lastTakeEntry else { return }
        let movedURL = StorageManager.shared.moveToRejected(fileURL: prevURL) ?? prevURL
        let rejectedEntry = ManifestEntry(
            wav: StorageManager.shared.relativePath(for: movedURL),
            text: prevEntry.text,
            prompt_id: prevEntry.prompt_id,
            template_id: prevEntry.template_id,
            session_id: prevEntry.session_id,
            split: prevEntry.split,
            distance: prevEntry.distance,
            fan_state: prevEntry.fan_state,
            speaker_id: prevEntry.speaker_id,
            audio_mode: prevEntry.audio_mode,
            mic_actual: prevEntry.mic_actual,
            orientation_actual: prevEntry.orientation_actual,
            voice_processing: prevEntry.voice_processing,
            thermal_state: StorageManager.thermalStateString(),
            noise_floor_dbfs: prevEntry.noise_floor_dbfs,
            rms_dbfs: prevEntry.rms_dbfs,
            peak_dbfs: prevEntry.peak_dbfs,
            clipped: prevEntry.clipped,
            route_changed: prevEntry.route_changed,
            duration_sec: prevEntry.duration_sec,
            timestamp: StorageManager.isoTimestamp(),
            rejected: true,
            reason: "user_retake",
            wav_format_ok: prevEntry.wav_format_ok
        )
        StorageManager.shared.appendManifest(rejectedEntry)
        rejectedCount += 1
        canMarkLastTakeBad = false
        lastTakeURL = nil
        lastTakeEntry = nil
        lastTakePrompt = nil
    }

    private func setChunkHandler(_ handler: (([Int16], AudioChunkStats) -> Void)?) {
        captureLock.lock()
        chunkHandler = handler
        captureLock.unlock()
    }

    private func captureFixedDuration(seconds: Double) async -> [Int16] {
        let lock = NSLock()
        var out: [Int16] = []
        setChunkHandler { samples, _ in
            lock.lock()
            out.append(contentsOf: samples)
            lock.unlock()
        }
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000.0))
        setChunkHandler(nil)
        lock.lock()
        let result = out
        lock.unlock()
        return result
    }

    private struct SpeechCaptureResult {
        let samples: [Int16]
        let hasSpeech: Bool
    }

    private func captureSpeechTake(
        thresholdDb: Double,
        preRollSamples: Int,
        postRollSamples: Int,
        minSpeechSec: Double,
        trailingSilenceSec: Double,
        maxDurationSec: Double
    ) async -> SpeechCaptureResult {
        let lock = NSLock()
        var preRoll: [Int16] = []
        var recorded: [Int16] = []
        var started = false
        var speechSamplesCount = 0
        var trailingSilenceSamples = 0
        var totalSamplesAfterStart = 0
        var done = false

        let sr = Int(AudioEngineController.targetSampleRate)
        let minSpeechSamples = Int(minSpeechSec * Double(sr))
        let silenceLimitSamples = Int(trailingSilenceSec * Double(sr))
        let maxTotalSamples = Int(maxDurationSec * Double(sr))

        setChunkHandler { samples, stats in
            lock.lock()
            defer { lock.unlock() }
            if done { return }

            if !started {
                preRoll.append(contentsOf: samples)
                if preRoll.count > preRollSamples {
                    preRoll.removeFirst(preRoll.count - preRollSamples)
                }
                if stats.rmsDbfs >= thresholdDb {
                    started = true
                    recorded.append(contentsOf: preRoll)
                    recorded.append(contentsOf: samples)
                    speechSamplesCount += samples.count
                    totalSamplesAfterStart += samples.count
                    trailingSilenceSamples = 0
                }
            } else {
                recorded.append(contentsOf: samples)
                totalSamplesAfterStart += samples.count
                if stats.rmsDbfs >= thresholdDb {
                    speechSamplesCount += samples.count
                    trailingSilenceSamples = 0
                } else {
                    trailingSilenceSamples += samples.count
                }

                if speechSamplesCount >= minSpeechSamples && trailingSilenceSamples >= silenceLimitSamples {
                    done = true
                } else if totalSamplesAfterStart >= maxTotalSamples {
                    done = true
                }
            }
        }

        let startTime = Date()
        while Date().timeIntervalSince(startTime) < maxDurationSec {
            if cancelRequested || configChangeHit { break }
            lock.lock()
            let finished = done
            lock.unlock()
            if finished { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }

        setChunkHandler(nil)
        lock.lock()
        let finalStarted = started
        let finalSpeech = speechSamplesCount
        var finalSamples = finalStarted ? recorded : preRoll
        let finalSilence = trailingSilenceSamples
        lock.unlock()

        if finalStarted && finalSilence > postRollSamples {
            let trimCount = min(finalSilence - postRollSamples, max(0, finalSamples.count - postRollSamples))
            if trimCount > 0 {
                finalSamples.removeLast(trimCount)
            }
        }

        let hasSpeech = finalStarted && finalSpeech >= minSpeechSamples
        return SpeechCaptureResult(samples: finalSamples, hasSpeech: hasSpeech)
    }

    private static func round2(_ value: Double) -> Double {
        (value * 100.0).rounded() / 100.0
    }
}
