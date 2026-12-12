import AVFoundation
import Foundation

final class AudioEngineController {
    static let targetSampleRate: Double = 16000.0
    static let beepSampleRate: Double = 44100.0

    let targetFormat: AVAudioFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 16000.0,
        channels: 1,
        interleaved: true
    )!

    private let beepFormat: AVAudioFormat = AVAudioFormat(
        standardFormatWithSampleRate: 44100.0,
        channels: 1
    )!

    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var converter: AVAudioConverter?
    private var installedInputFormat: AVAudioFormat?
    private var observers: [NSObjectProtocol] = []

    private let stateLock = NSLock()
    private var _routeChangedDuringTake: Bool = false
    private var _currentMode: AudioMode = .videoRecordingRaw
    private var _currentRouteInfo: ActualRouteInfo = ActualRouteInfo(
        micActual: "unknown",
        orientationActual: "unknown",
        voiceProcessing: false,
        inputSampleRate: 0,
        inputChannels: 0
    )

    var onConvertedChunk: (([Int16], AudioChunkStats) -> Void)?
    var onEngineConfigurationChanged: (() -> Void)?
    var onInterruptionBegan: (() -> Void)?
    var onRouteChanged: ((String) -> Void)?

    var currentRouteInfo: ActualRouteInfo {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _currentRouteInfo
    }

    var routeChangedDuringTake: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _routeChangedDuringTake
        }
        set {
            stateLock.lock()
            _routeChangedDuringTake = newValue
            stateLock.unlock()
        }
    }

    init() {
        registerNotifications()
    }

    deinit {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
        observers.removeAll()
        stopAndTeardown()
    }

    static func requestRecordPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    static func availableBuiltInMicDataSources() -> [AVAudioSessionDataSourceDescription] {
        let session = AVAudioSession.sharedInstance()
        guard let inputs = session.availableInputs,
              let builtIn = inputs.first(where: { $0.portType == .builtInMic }) else {
            return []
        }
        return builtIn.dataSources ?? []
    }

    func resetRouteChangedFlag() {
        routeChangedDuringTake = false
    }

    func configureAndStart(
        mode: AudioMode,
        preferredDataSourceID: NSNumber? = nil
    ) async throws -> ActualRouteInfo {
        stopAndTeardown()

        let session = AVAudioSession.sharedInstance()
        let sessionMode: AVAudioSession.Mode = (mode == .voiceChatAEC) ? .voiceChat : .videoRecording
        // Explicitly do NOT include .allowBluetooth or .allowBluetoothA2DP.
        try session.setCategory(.playAndRecord, mode: sessionMode, options: [.defaultToSpeaker])

        if let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
            let sources = builtIn.dataSources ?? []
            let chosen: AVAudioSessionDataSourceDescription?
            if let reqID = preferredDataSourceID {
                chosen = sources.first(where: { $0.dataSourceID == reqID })
            } else {
                chosen = sources.first(where: { $0.orientation == .back })
            }
            if let ds = chosen {
                try? builtIn.setPreferredDataSource(ds)
            }
            try? session.setPreferredInput(builtIn)
        }

        try session.setActive(true)

        // Always create a brand-new AVAudioEngine when changing mode or source.
        let newEngine = AVAudioEngine()
        let newPlayer = AVAudioPlayerNode()

        do {
            try newEngine.inputNode.setVoiceProcessingEnabled(mode.requestsVoiceProcessing)
        } catch {
            StorageManager.shared.appendEvent(
                type: "voice_processing_error",
                detail: "mode=\(mode.rawValue) err=\(error.localizedDescription)"
            )
        }

        newEngine.attach(newPlayer)
        newEngine.connect(newPlayer, to: newEngine.mainMixerNode, format: beepFormat)
        newEngine.prepare()

        // Read input format AFTER voice processing configuration and prepare().
        var inputFormat = newEngine.inputNode.outputFormat(forBus: 0)
        var attempts = 0
        while (inputFormat.sampleRate == 0 || inputFormat.channelCount == 0) && attempts < 5 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            inputFormat = newEngine.inputNode.outputFormat(forBus: 0)
            attempts += 1
        }

        guard inputFormat.sampleRate > 0 && inputFormat.channelCount > 0 else {
            throw NSError(
                domain: "ALDENPodRecorder.Audio",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Định dạng micro không hợp lệ sau khi khởi tạo."]
            )
        }

        guard let conv = buildConverter(from: inputFormat) else {
            throw NSError(
                domain: "ALDENPodRecorder.Audio",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Không tạo được AVAudioConverter về 16kHz Int16 mono."]
            )
        }

        stateLock.lock()
        self.engine = newEngine
        self.playerNode = newPlayer
        self.converter = conv
        self.installedInputFormat = inputFormat
        self._currentMode = mode
        stateLock.unlock()

        newEngine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            self?.handleInputBuffer(buffer)
        }

        try newEngine.start()

        // Wait >= 0.7 s for route & AEC to stabilize before measuring or recording.
        try? await Task.sleep(nanoseconds: 750_000_000)

        let info = readActualRouteInfo(
            engine: newEngine,
            inputFormat: inputFormat
        )
        stateLock.lock()
        self._currentRouteInfo = info
        self._routeChangedDuringTake = false
        stateLock.unlock()

        StorageManager.shared.appendEvent(
            type: "engine_started",
            detail: "mode=\(mode.rawValue) sr=\(Int(inputFormat.sampleRate)) ch=\(inputFormat.channelCount) vp=\(info.voiceProcessing)",
            micActual: info.micActual,
            orientationActual: info.orientationActual
        )

        return info
    }

    func stopAndTeardown() {
        stateLock.lock()
        let oldEngine = self.engine
        let oldPlayer = self.playerNode
        self.engine = nil
        self.playerNode = nil
        self.converter = nil
        self.installedInputFormat = nil
        stateLock.unlock()

        if let eng = oldEngine {
            eng.inputNode.removeTap(onBus: 0)
            oldPlayer?.stop()
            eng.stop()
            eng.reset()
        }
    }

    private func buildConverter(from inputFormat: AVAudioFormat) -> AVAudioConverter? {
        guard let conv = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            return nil
        }
        conv.sampleRateConverterQuality = .max
        if inputFormat.channelCount > 1 {
            conv.channelMap = [NSNumber(value: 0)]
        }
        return conv
    }

    private func handleInputBuffer(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }

        stateLock.lock()
        var conv = self.converter
        let callback = self.onConvertedChunk
        stateLock.unlock()

        guard let activeCallback = callback else { return }

        if conv == nil || buffer.format != conv?.inputFormat {
            if let rebuilt = buildConverter(from: buffer.format) {
                stateLock.lock()
                self.converter = rebuilt
                self._routeChangedDuringTake = true
                stateLock.unlock()
                conv = rebuilt
            } else {
                return
            }
        }

        guard let activeConverter = conv else { return }

        let ratio = Self.targetSampleRate / max(buffer.format.sampleRate, 1.0)
        let outCapacity = AVAudioFrameCount(max(64, Double(buffer.frameLength) * ratio + 32))
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
            return
        }

        var didProvide = false
        var error: NSError?
        let status = activeConverter.convert(to: outBuffer, error: &error) { _, outStatus in
            if didProvide {
                outStatus.pointee = .noDataNow
                return nil
            }
            didProvide = true
            outStatus.pointee = .haveData
            return buffer
        }

        if error != nil || status == .error || outBuffer.frameLength == 0 {
            return
        }

        guard let int16Ptr = outBuffer.int16ChannelData?[0] else { return }
        let count = Int(outBuffer.frameLength)
        let samples = Array(UnsafeBufferPointer(start: int16Ptr, count: count))
        let stats = Self.computeStats(samples: samples)
        activeCallback(samples, stats)
    }

    func playBeepSequence(
        count: Int,
        frequency: Double = 440.0,
        durationMs: Int = 150,
        gapMs: Int = 140
    ) async {
        guard count > 0 else { return }
        stateLock.lock()
        let activeEngine = self.engine
        let activePlayer = self.playerNode
        stateLock.unlock()

        guard let eng = activeEngine, let player = activePlayer, eng.isRunning else {
            return
        }

        let sr = Self.beepSampleRate
        let toneFrames = max(1, Int(sr * Double(durationMs) / 1000.0))
        let gapFrames = max(0, Int(sr * Double(gapMs) / 1000.0))
        let fadeFrames = min(toneFrames / 2, max(1, Int(sr * 0.005))) // 5 ms fade
        let totalFrames = count * toneFrames + max(0, count - 1) * gapFrames

        guard let buffer = AVAudioPCMBuffer(pcmFormat: beepFormat, frameCapacity: AVAudioFrameCount(totalFrames)),
              let ch = buffer.floatChannelData?[0] else {
            return
        }
        buffer.frameLength = AVAudioFrameCount(totalFrames)

        var idx = 0
        for i in 0..<count {
            for f in 0..<toneFrames {
                let phase = 2.0 * Double.pi * frequency * Double(f) / sr
                var env = 1.0
                if f < fadeFrames {
                    env = Double(f) / Double(fadeFrames)
                } else if f >= toneFrames - fadeFrames {
                    env = Double(toneFrames - 1 - f) / Double(fadeFrames)
                }
                ch[idx] = Float(0.75 * env * sin(phase))
                idx += 1
            }
            if i < count - 1 {
                for _ in 0..<gapFrames {
                    ch[idx] = 0
                    idx += 1
                }
            }
        }

        if !player.isPlaying {
            player.play()
        }

        let totalSec = Double(totalFrames) / sr
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let lock = NSLock()
            var resumed = false
            let finish: () -> Void = {
                lock.lock()
                let shouldResume = !resumed
                resumed = true
                lock.unlock()
                if shouldResume {
                    continuation.resume()
                }
            }

            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
                finish()
            }

            let timeout = totalSec + 1.0
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) {
                finish()
            }
        }
    }

    func writeInt16SamplesToWav(samples: [Int16], url: URL) throws -> Bool {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        do {
            let file = try AVAudioFile(
                forWriting: url,
                settings: targetFormat.settings,
                commonFormat: .pcmFormatInt16,
                interleaved: true
            )
            let chunkSize = 16000
            var offset = 0
            while offset < samples.count {
                let count = min(chunkSize, samples.count - offset)
                guard let buf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: AVAudioFrameCount(count)),
                      let dst = buf.int16ChannelData?[0] else {
                    break
                }
                buf.frameLength = AVAudioFrameCount(count)
                samples.withUnsafeBufferPointer { srcPtr in
                    if let base = srcPtr.baseAddress {
                        dst.update(from: base.advanced(by: offset), count: count)
                    }
                }
                try file.write(from: buf)
                offset += count
            }
        }

        return StorageManager.verifyWavFormat(url: url)
    }

    static func computeStats(samples: [Int16]) -> AudioChunkStats {
        guard !samples.isEmpty else {
            return AudioChunkStats(rmsDbfs: -96.0, peakDbfs: -96.0, clipped: false)
        }
        var sumSq: Double = 0.0
        var maxAbs: Int = 0
        var clipped = false
        for s in samples {
            let v = Int(s)
            if v >= 32767 || v <= -32767 {
                clipped = true
            }
            let a = abs(v)
            if a > maxAbs { maxAbs = a }
            let norm = Double(v) / 32768.0
            sumSq += norm * norm
        }
        let rms = sqrt(sumSq / Double(samples.count))
        let peak = Double(maxAbs) / 32768.0
        let rmsDb = (rms > 1e-6) ? 20.0 * log10(rms) : -96.0
        let peakDb = (peak > 1e-6) ? 20.0 * log10(peak) : -96.0
        return AudioChunkStats(rmsDbfs: rmsDb, peakDbfs: peakDb, clipped: clipped)
    }

    static func orientationName(_ orientation: AVAudioSession.Orientation?) -> String {
        guard let o = orientation else { return "none" }
        switch o {
        case .back: return "back"
        case .front: return "front"
        case .top: return "top"
        case .bottom: return "bottom"
        case .left: return "left"
        case .right: return "right"
        default: return "unknown"
        }
    }

    private func readActualRouteInfo(engine: AVAudioEngine, inputFormat: AVAudioFormat) -> ActualRouteInfo {
        let session = AVAudioSession.sharedInstance()
        if let port = session.currentRoute.inputs.first {
            let ds = port.selectedDataSource
            let dsName = ds?.dataSourceName ?? "default"
            let orient = Self.orientationName(ds?.orientation)
            return ActualRouteInfo(
                micActual: "\(port.portName) / \(dsName)",
                orientationActual: orient,
                voiceProcessing: engine.inputNode.isVoiceProcessingEnabled,
                inputSampleRate: inputFormat.sampleRate,
                inputChannels: inputFormat.channelCount
            )
        }
        return ActualRouteInfo(
            micActual: "none",
            orientationActual: "none",
            voiceProcessing: engine.inputNode.isVoiceProcessingEnabled,
            inputSampleRate: inputFormat.sampleRate,
            inputChannels: inputFormat.channelCount
        )
    }

    private func registerNotifications() {
        let nc = NotificationCenter.default

        let routeObs = nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            guard let self = self else { return }
            let reasonNum = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue ?? 0
            let info = self.currentRouteInfo
            self.routeChangedDuringTake = true
            let detail = "reason=\(reasonNum)"
            StorageManager.shared.appendEvent(
                type: "route_change",
                detail: detail,
                micActual: info.micActual,
                orientationActual: info.orientationActual
            )
            self.onRouteChanged?(detail)
        }

        let intObs = nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            guard let self = self else { return }
            let typeNum = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue ?? 0
            let info = self.currentRouteInfo
            if typeNum == AVAudioSession.InterruptionType.began.rawValue {
                self.routeChangedDuringTake = true
                StorageManager.shared.appendEvent(
                    type: "interruption_began",
                    detail: "Audio session interrupted",
                    micActual: info.micActual,
                    orientationActual: info.orientationActual
                )
                self.onInterruptionBegan?()
            } else {
                StorageManager.shared.appendEvent(
                    type: "interruption_ended",
                    detail: "Audio session interruption ended",
                    micActual: info.micActual,
                    orientationActual: info.orientationActual
                )
            }
        }

        let cfgObs = nc.addObserver(
            forName: NSNotification.Name.AVAudioEngineConfigurationChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self = self else { return }
            let info = self.currentRouteInfo
            self.routeChangedDuringTake = true
            StorageManager.shared.appendEvent(
                type: "engine_config_change",
                detail: "AVAudioEngineConfigurationChange received",
                micActual: info.micActual,
                orientationActual: info.orientationActual
            )
            self.onEngineConfigurationChanged?()
        }

        observers = [routeObs, intObs, cfgObs]
    }
}
