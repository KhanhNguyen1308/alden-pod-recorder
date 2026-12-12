import SwiftUI
import UniformTypeIdentifiers

struct Mode2ScriptRecorderView: View {
    @StateObject private var runner = ScriptSessionRunner()

    @State private var sessionId = StorageManager.defaultSessionId(prefix: "sess")
    @State private var split: SplitType = .train
    @State private var distance = "1.2"
    @State private var fanState = "low"
    @State private var speakerId = "spk01"
    @State private var audioMode: AudioMode = .videoRecordingRaw
    @State private var enableThermalCamera = false
    @State private var enableVolumeButtonRetake = false
    @State private var thresholdOffsetDb = 11.0
    @State private var showImporter = false

    private let distances = ["0.5", "1.2", "2.0"]
    private let fanStates = ["low", "high"]

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Cấu hình phiên")) {
                    TextField("session_id", text: $sessionId)
                    TextField("speaker_id", text: $speakerId)

                    Picker("split", selection: $split) {
                        ForEach(SplitType.allCases) { s in
                            Text(s.rawValue).tag(s)
                        }
                    }
                    .pickerStyle(.segmented)

                    Picker("Khoảng cách (m)", selection: $distance) {
                        ForEach(distances, id: \.self) { d in
                            Text("\(d) m").tag(d)
                        }
                    }
                    .pickerStyle(.segmented)

                    Picker("Quạt", selection: $fanState) {
                        ForEach(fanStates, id: \.self) { f in
                            Text(f).tag(f)
                        }
                    }
                    .pickerStyle(.segmented)

                    Picker("Audio Mode", selection: $audioMode) {
                        ForEach(AudioMode.allCases) { m in
                            Text(m.shortLabel).tag(m)
                        }
                    }

                    VStack(alignment: .leading) {
                        Text("Ngưỡng giọng nói: nền + \(String(format: "%.0f", thresholdOffsetDb)) dB")
                            .font(.caption)
                        Slider(value: $thresholdOffsetDb, in: 10...12, step: 0.5)
                    }

                    Toggle("Bật tải nhiệt camera sau (720p30, không preview)", isOn: $enableThermalCamera)
                    Toggle("Phím âm lượng = Thu lại (khuyến nghị âm lượng 60–70%)", isOn: $enableVolumeButtonRetake)
                }
                .disabled(runner.isRunning)

                Section(header: Text("Kịch bản (\(runner.prompts.count) câu)")) {
                    Button {
                        showImporter = true
                    } label: {
                        Label("Nhập kịch bản (.txt / .jsonl)", systemImage: "doc.badge.plus")
                    }
                    .disabled(runner.isRunning)

                    Button("Dùng 20 câu mặc định trung tính") {
                        runner.resetToDefaultPrompts()
                    }
                    .disabled(runner.isRunning)
                }

                Section(header: Text("Trạng thái")) {
                    Text(runner.statusText)
                        .font(.footnote)
                    if let err = runner.errorMessage {
                        Text(err)
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                    if !runner.currentPromptText.isEmpty {
                        Text("“\(runner.currentPromptText)”")
                            .font(.headline)
                    }
                    HStack {
                        Text("Câu: \(runner.currentIndex)/\(runner.prompts.count)")
                        Spacer()
                        Text("Lưu: \(runner.totalTakesSaved)")
                        Spacer()
                        Text("Từ chối: \(runner.rejectedCount)")
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)

                    if runner.isRunning {
                        Button {
                            runner.markLastTakeBadAndRetake()
                        } label: {
                            Label("Đánh dấu hỏng & Thu lại", systemImage: "arrow.uturn.backward.circle.fill")
                        }
                        .disabled(!runner.canMarkLastTakeBad)

                        Button(role: .destructive) {
                            runner.stop()
                        } label: {
                            Label("Dừng phiên", systemImage: "stop.circle.fill")
                        }
                    } else {
                        Button {
                            let cfg = SessionConfig(
                                sessionId: sessionId,
                                split: split,
                                distance: distance,
                                fanState: fanState,
                                speakerId: speakerId,
                                audioMode: audioMode,
                                enableThermalCamera: enableThermalCamera,
                                enableVolumeButtonRetake: enableVolumeButtonRetake,
                                speechThresholdOffsetDb: thresholdOffsetDb
                            )
                            Task { await runner.startSession(config: cfg) }
                        } label: {
                            Label("Bắt đầu thu rảnh tay", systemImage: "record.circle.fill")
                        }
                    }
                }
            }
            .navigationTitle("Chế độ 2: Thu kịch bản")
            .navigationBarTitleDisplayMode(.inline)
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.plainText, .data],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    runner.importScript(url: url)
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}
