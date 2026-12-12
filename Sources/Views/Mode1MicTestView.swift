import SwiftUI

struct Mode1MicTestView: View {
    @StateObject private var runner = MicTestRunner()
    @State private var freeMode: AudioMode = .videoRecordingRaw

    var body: some View {
        NavigationView {
            List {
                Section(header: Text("Điều khiển")) {
                    Text(runner.statusText)
                        .font(.footnote)
                        .foregroundColor(.secondary)

                    Toggle("Đọc thêm giọng Việt (nếu có vi-VN)", isOn: $runner.useOptionalVietnameseCue)

                    if runner.isRunning || runner.isFreeRecording {
                        Button(role: .destructive) {
                            runner.stop()
                        } label: {
                            Label("Dừng", systemImage: "stop.circle.fill")
                        }
                    } else {
                        Button {
                            Task { await runner.runFullMicTest() }
                        } label: {
                            Label("Chạy kiểm tra tự động (Mode A & B)", systemImage: "play.circle.fill")
                        }
                    }

                    Text("Quy ước bíp: 1 bíp = gõ camera sau • 2 bíp = gõ mép dưới • 3 bíp = im lặng.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section(header: Text("Ghi thử tự do 20 giây")) {
                    Picker("Chế độ", selection: $freeMode) {
                        ForEach(AudioMode.allCases) { mode in
                            Text(mode.shortLabel).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    Button {
                        Task { await runner.recordFree20Seconds(mode: freeMode) }
                    } label: {
                        Label("Ghi 20 giây", systemImage: "mic.fill")
                    }
                    .disabled(runner.isRunning || runner.isFreeRecording)

                    if let url = runner.lastFreeRecordingURL {
                        Button {
                            runner.playLastFreeRecording()
                        } label: {
                            Label("Nghe lại (\(url.lastPathComponent))", systemImage: "speaker.wave.2.fill")
                        }
                    }
                }

                if !runner.entries.isEmpty {
                    Section(header: Text("Kết quả (mic_test_report.json)")) {
                        ForEach(runner.entries) { e in
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(e.mode) • \(e.mic_actual)")
                                    .font(.subheadline)
                                    .fontWeight(.semibold)
                                Text("Yêu cầu: \(e.requested_data_source) • Hướng thực: \(e.orientation_actual) • VP: \(e.voice_processing ? "ON" : "OFF")")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                HStack {
                                    Text("Cam: \(String(format: "%.1f", e.peak_camera_dbfs)) dBFS")
                                    Spacer()
                                    Text("Dưới: \(String(format: "%.1f", e.peak_bottom_dbfs)) dBFS")
                                    Spacer()
                                    Text("Nền: \(String(format: "%.1f", e.noise_floor_dbfs))")
                                }
                                .font(.caption2)
                                Text("Delta: \(String(format: "%.1f", e.delta_db)) dB • \(e.suggestion)")
                                    .font(.caption)
                                    .foregroundColor(e.invalid_low_snr ? .orange : .primary)
                                Text(e.agc_note)
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
            .navigationTitle("Chế độ 1: Kiểm tra Mic")
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(.stack)
    }
}
