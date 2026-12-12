import SwiftUI

struct ContentView: View {
    var body: some View {
        TabView {
            Mode1MicTestView()
                .tabItem {
                    Label("Kiểm tra Mic", systemImage: "waveform.path.ecg")
                }

            Text("Chế độ 2 sẽ sẵn sàng ở cột mốc M2.")
                .foregroundColor(.secondary)
                .tabItem {
                    Label("Thu kịch bản", systemImage: "list.bullet.rectangle")
                }

            Text("Chế độ 3 sẽ sẵn sàng ở cột mốc M3.")
                .foregroundColor(.secondary)
                .tabItem {
                    Label("Ghi nền dài", systemImage: "moon.fill")
                }
        }
    }
}
