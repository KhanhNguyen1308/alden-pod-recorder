import SwiftUI

struct ContentView: View {
    var body: some View {
        TabView {
            Mode1MicTestView()
                .tabItem {
                    Label("Kiểm tra Mic", systemImage: "waveform.path.ecg")
                }

            Mode2ScriptRecorderView()
                .tabItem {
                    Label("Thu kịch bản", systemImage: "list.bullet.rectangle")
                }

            Mode3BackgroundView()
                .tabItem {
                    Label("Ghi nền dài", systemImage: "moon.fill")
                }

            Mode4DepthCalibrationView()
                .tabItem {
                    Label("Hiệu chuẩn Cam", systemImage: "camera.metering.matrix")
                }
        }
    }
}
