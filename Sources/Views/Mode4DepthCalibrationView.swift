import AVFoundation
import SwiftUI

struct DepthCameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.previewLayer.videoGravity = .resizeAspect
        view.previewLayer.session = session
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
        }
    }

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass {
            return AVCaptureVideoPreviewLayer.self
        }

        var previewLayer: AVCaptureVideoPreviewLayer {
            return layer as! AVCaptureVideoPreviewLayer
        }
    }
}

struct Mode4DepthCalibrationView: View {
    @StateObject private var recorder = DepthCalibrationRecorder()

    private let distanceTags = ["0.2m-0.8m", "0.5m-1.5m", "0.2m-3.0m"]

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 14) {
                    ZStack(alignment: .topLeading) {
                        DepthCameraPreviewView(session: recorder.session)
                            .aspectRatio(4.0 / 3.0, contentMode: .fit)
                            .background(Color.black)
                            .cornerRadius(10)
                            .clipped()

                        VStack(alignment: .leading, spacing: 2) {
                            Text("4:3 • \(recorder.resolutionText)")
                                .font(.system(.caption2, design: .monospaced))
                            if let fx = recorder.liveFx,
                               let fy = recorder.liveFy,
                               let cx = recorder.liveCx,
                               let cy = recorder.liveCy {
                                Text(String(format: "fx=%.1f fy=%.1f cx=%.1f cy=%.1f", fx, fy, cx, cy))
                                    .font(.system(.caption2, design: .monospaced))
                            } else {
                                Text(recorder.intrinsicsSupported ? "Đang chờ ma trận K..." : "Không có K trực tiếp")
                                    .font(.system(.caption2, design: .monospaced))
                            }
                        }
                        .foregroundColor(.white)
                        .padding(6)
                        .background(Color.black.opacity(0.6))
                        .cornerRadius(6)
                        .padding(8)
                    }
                    .padding(.horizontal)

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Ống kính camera sau")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Picker("Ống kính", selection: Binding(
                            get: { recorder.selectedLens },
                            set: { recorder.switchLens(to: $0) }
                        )) {
                            ForEach(RearCameraLens.allCases) { lens in
                                Text(lens.displayName).tag(lens)
                            }
                        }
                        .pickerStyle(.segmented)
                        .disabled(recorder.isRecording)

                        Text("Phạm vi khoảng cách mẫu")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Picker("Khoảng cách", selection: $recorder.sceneDistanceTag) {
                            ForEach(distanceTags, id: \.self) { tag in
                                Text(tag).tag(tag)
                            }
                        }
                        .pickerStyle(.segmented)
                        .disabled(recorder.isRecording)

                        Toggle("Khóa tiêu cự (Focus Lock)", isOn: $recorder.lockFocus)
                            .onChange(of: recorder.lockFocus) { _ in
                                recorder.applyCameraLocks()
                            }
                            .disabled(recorder.isRecording)

                        if recorder.lockFocus && recorder.selectedLens == .wide {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(String(format: "Vị trí thấu kính: %.2f (0.0 gần ~0.2m → 1.0 vô cực)", recorder.targetLensPosition))
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                Slider(value: $recorder.targetLensPosition, in: 0.0...1.0, step: 0.05) { editing in
                                    if !editing {
                                        recorder.applyCameraLocks()
                                    }
                                }
                                .disabled(recorder.isRecording)
                            }
                        }

                        Toggle("Khóa phơi sáng & cân bằng trắng (AE/AWB)", isOn: $recorder.lockExposureAndWB)
                            .onChange(of: recorder.lockExposureAndWB) { _ in
                                recorder.applyCameraLocks()
                            }
                            .disabled(recorder.isRecording)

                        TextField("Ghi chú cảnh quay (tùy chọn)", text: $recorder.notes)
                            .textFieldStyle(.roundedBorder)
                            .disabled(recorder.isRecording)
                    }
                    .padding(.horizontal)

                    VStack(spacing: 6) {
                        Text(recorder.statusText)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)

                        if recorder.isRecording {
                            Text(String(format: "Thời gian: %02d:%02d • Frame: %d", recorder.elapsedSeconds / 60, recorder.elapsedSeconds % 60, recorder.framesRecorded))
                                .font(.system(.caption, design: .monospaced))
                                .foregroundColor(.red)
                        }

                        if !recorder.lastSavedFolder.isEmpty {
                            Text("Đã lưu: Documents/\(recorder.lastSavedFolder)")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundColor(.green)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal)
                        }
                    }

                    Button {
                        if recorder.isRecording {
                            recorder.stopRecording()
                        } else {
                            recorder.startRecording()
                        }
                    } label: {
                        Text(recorder.isRecording ? "Dừng & Xuất intrinsics.json" : "Bắt đầu quay hiệu chuẩn 4:3")
                            .font(.headline)
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(recorder.isRecording ? Color.red : Color.accentColor)
                            .cornerRadius(10)
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 16)
                }
                .padding(.top, 8)
            }
            .navigationTitle("Hiệu chuẩn Camera")
            .onAppear {
                recorder.startPreview()
            }
            .onDisappear {
                if recorder.isRecording {
                    recorder.stopRecording()
                }
                recorder.stopPreview()
            }
        }
    }
}
