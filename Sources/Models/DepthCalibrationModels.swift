import AVFoundation
import Foundation

enum RearCameraLens: String, CaseIterable, Codable, Identifiable {
    case wide = "wide_1x"
    case ultraWide = "ultra_wide_0.5x"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .wide:
            return "Góc rộng (1x)"
        case .ultraWide:
            return "Siêu rộng (0.5x)"
        }
    }

    var deviceType: AVCaptureDevice.DeviceType {
        switch self {
        case .wide:
            return .builtInWideAngleCamera
        case .ultraWide:
            return .builtInUltraWideCamera
        }
    }
}

struct CameraIntrinsicSnapshot: Codable {
    let timestamp_sec: Double
    let frame_index: Int
    let width: Int
    let height: Int
    let intrinsic_matrix_row_major: [Float]
    let fx: Float
    let fy: Float
    let cx: Float
    let cy: Float
    let lens_position: Float
    let iso: Float
    let exposure_duration_sec: Double
}

struct DepthCalibrationMetadata: Codable {
    let session_id: String
    let timestamp_utc: String
    let device_model: String
    let lens_type: String
    let aspect_ratio: String
    let video_file: String
    let video_width: Int
    let video_height: Int
    let target_fps: Int
    let focus_locked: Bool
    let locked_lens_position: Float
    let exposure_locked: Bool
    let white_balance_locked: Bool
    let video_stabilization_off: Bool
    let intrinsic_delivery_supported: Bool
    let intrinsic_delivery_enabled: Bool
    let frames_recorded: Int
    let intrinsic_samples_count: Int
    let duration_sec: Double
    let scene_distance_tag: String
    let notes: String
    let intrinsic_matrix_avg_row_major: [Float]?
    let intrinsic_samples: [CameraIntrinsicSnapshot]
}
