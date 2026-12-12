import SwiftUI

struct Mode3BackgroundView: View {
    @StateObject private var recorder = BackgroundRecorder()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 24) {
                Text("Chế độ 3: Ghi nền dài (300s/đoạn)")
                    .font(.headline)
                    .foregroundColor(recorder.isRecording ? Color.white.opacity(0.35) : .white)

                if !recorder.isRecording {
                    Picker("Audio Mode", selection: $recorder.audioMode) {
                        ForEach(AudioMode.allCases) { m in
                            Text(m.shortLabel).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .colorScheme(.dark)
                }

                VStack(spacing: 8) {
                    Text(formatElapsed(recorder.elapsedSeconds))
                        .font(.system(size: 42, weight: .light, design: .monospaced))
                        .foregroundColor(recorder.isRecording ? Color.white.opacity(0.28) : .white)

                    Text("Đoạn: \(recorder.segmentCount) • Nhiệt: \(recorder.thermalStateText)")
                        .font(.caption)
                        .foregroundColor(recorder.isRecording ? Color.white.opacity(0.28) : .gray)
                }

                Text(recorder.statusText)
                    .font(.caption)
                    .foregroundColor(recorder.isRecording ? Color.white.opacity(0.25) : .gray)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)

                if recorder.isRecording {
                    Button {
                        recorder.stop()
                    } label: {
                        Text("Dừng ghi nền")
                            .font(.subheadline)
                            .foregroundColor(Color.red.opacity(0.55))
                            .padding(.horizontal, 28)
                            .padding(.vertical, 12)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(Color.red.opacity(0.35), lineWidth: 1)
                            )
                    }
                } else {
                    Button {
                        Task { await recorder.start() }
                    } label: {
                        Text("Bắt đầu ghi nền dài")
                            .font(.headline)
                            .foregroundColor(.white)
                            .padding(.horizontal, 28)
                            .padding(.vertical, 12)
                            .background(Color.accentColor)
                            .cornerRadius(10)
                    }
                }
            }
        }
        .onDisappear {
            if recorder.isRecording {
                recorder.stop()
            }
        }
    }

    private func formatElapsed(_ sec: Int) -> String {
        let h = sec / 3600
        let m = (sec % 3600) / 60
        let s = sec % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }
}
