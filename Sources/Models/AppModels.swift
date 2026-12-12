import Foundation

enum AudioMode: String, CaseIterable, Codable, Identifiable {
    case voiceChatAEC = "voiceChat_aec"
    case videoRecordingRaw = "videoRecording_raw"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .voiceChatAEC:
            return "Mode A (voiceChat + AEC)"
        case .videoRecordingRaw:
            return "Mode B (videoRecording thô)"
        }
    }

    var shortLabel: String {
        switch self {
        case .voiceChatAEC:
            return "Mode A"
        case .videoRecordingRaw:
            return "Mode B"
        }
    }

    var requestsVoiceProcessing: Bool {
        switch self {
        case .voiceChatAEC:
            return true
        case .videoRecordingRaw:
            return false
        }
    }
}

enum SplitType: String, CaseIterable, Codable, Identifiable {
    case train = "train"
    case test = "test"

    var id: String { rawValue }
}

struct PromptItem: Codable, Identifiable, Equatable {
    let templateId: String
    let promptId: String
    let text: String

    var id: String { "\(templateId)_\(promptId)" }
}

struct SessionConfig {
    var sessionId: String
    var split: SplitType
    var distance: String
    var fanState: String
    var speakerId: String
    var audioMode: AudioMode
    var enableThermalCamera: Bool
    var enableVolumeButtonRetake: Bool = false
    var speechThresholdOffsetDb: Double = 11.0
}

struct ActualRouteInfo {
    let micActual: String
    let orientationActual: String
    let voiceProcessing: Bool
    let inputSampleRate: Double
    let inputChannels: UInt32
}

struct AudioChunkStats {
    let rmsDbfs: Double
    let peakDbfs: Double
    let clipped: Bool
}

struct ManifestEntry: Codable {
    let wav: String?
    let text: String?
    let prompt_id: String?
    let template_id: String?
    let session_id: String?
    let split: String?
    let distance: String?
    let fan_state: String?
    let speaker_id: String?
    let audio_mode: String?
    let mic_actual: String?
    let orientation_actual: String?
    let voice_processing: Bool?
    let thermal_state: String?
    let noise_floor_dbfs: Double?
    let rms_dbfs: Double?
    let peak_dbfs: Double?
    let clipped: Bool?
    let route_changed: Bool?
    let duration_sec: Double?
    let timestamp: String
    let rejected: Bool
    let reason: String?
    let wav_format_ok: Bool

    enum CodingKeys: String, CodingKey {
        case wav
        case text
        case prompt_id
        case template_id
        case session_id
        case split
        case distance
        case fan_state
        case speaker_id
        case audio_mode
        case mic_actual
        case orientation_actual
        case voice_processing
        case thermal_state
        case noise_floor_dbfs
        case rms_dbfs
        case peak_dbfs
        case clipped
        case route_changed
        case duration_sec
        case timestamp
        case rejected
        case reason
        case wav_format_ok
    }

    // Explicitly encode Optional properties as JSON null rather than omitting keys.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(wav, forKey: .wav)
        try c.encode(text, forKey: .text)
        try c.encode(prompt_id, forKey: .prompt_id)
        try c.encode(template_id, forKey: .template_id)
        try c.encode(session_id, forKey: .session_id)
        try c.encode(split, forKey: .split)
        try c.encode(distance, forKey: .distance)
        try c.encode(fan_state, forKey: .fan_state)
        try c.encode(speaker_id, forKey: .speaker_id)
        try c.encode(audio_mode, forKey: .audio_mode)
        try c.encode(mic_actual, forKey: .mic_actual)
        try c.encode(orientation_actual, forKey: .orientation_actual)
        try c.encode(voice_processing, forKey: .voice_processing)
        try c.encode(thermal_state, forKey: .thermal_state)
        try c.encode(noise_floor_dbfs, forKey: .noise_floor_dbfs)
        try c.encode(rms_dbfs, forKey: .rms_dbfs)
        try c.encode(peak_dbfs, forKey: .peak_dbfs)
        try c.encode(clipped, forKey: .clipped)
        try c.encode(route_changed, forKey: .route_changed)
        try c.encode(duration_sec, forKey: .duration_sec)
        try c.encode(timestamp, forKey: .timestamp)
        try c.encode(rejected, forKey: .rejected)
        try c.encode(reason, forKey: .reason)
        try c.encode(wav_format_ok, forKey: .wav_format_ok)
    }
}

struct MicTestEntry: Codable, Identifiable {
    let id: String
    let mode: String
    let requested_data_source: String
    let mic_actual: String
    let orientation_actual: String
    let voice_processing: Bool
    let peak_camera_dbfs: Double
    let peak_bottom_dbfs: Double
    let noise_floor_dbfs: Double
    let delta_db: Double
    let camera_valid: Bool
    let bottom_valid: Bool
    let invalid_low_snr: Bool
    let suggestion: String
    let agc_note: String
    let route_changed: Bool
}

struct MicTestReport: Codable {
    let timestamp: String
    let device_model: String
    let entries: [MicTestEntry]
    let general_note: String
}

struct EventLogEntry: Codable {
    let timestamp: String
    let event_type: String
    let detail: String
    let mic_actual: String?
    let orientation_actual: String?
}

struct ThermalLogEntry: Codable {
    let timestamp: String
    let thermal_state: String
    let mic_actual: String?
    let orientation_actual: String?
    let segment_index: Int
}
