import SwiftUI

@main
struct ScreenAILinkApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

struct ContentView: View {
    @State private var pcIP: String = "192.168.1.100"
    
    var body: some View {
        NavigationView {
            VStack(spacing: 20) {
                Image(systemName: "desktopcomputer.and.arrow.down")
                    .font(.system(size: 56))
                    .foregroundColor(.blue)
                    .padding(.top, 20)
                
                Text("ScreenAI Link")
                    .font(.title.bold())
                
                Text("极低延迟投屏 + 端侧视觉计算骨架")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                
                VStack(alignment: .leading, spacing: 10) {
                    Text("电脑局域网 IP（第 4 步启用）")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    TextField("输入电脑 IP", text: $pcIP)
                        .textFieldStyle(.roundedBorder)
                        .keyboardType(.decimalPad)
                }
                .padding(.horizontal)
                
                // 预留插件槽位看板
                GroupBox(label: Label("框架插槽状态", systemImage: "puzzlepiece.extension")) {
                    VStack(alignment: .leading, spacing: 8) {
                        SlotRow(title: "1. 视频硬解显示轨 (VideoToolbox+Metal)", status: "第4步接入", color: .orange)
                        SlotRow(title: "2. 视觉 AI 推理轨 (YOLO CoreML)", status: "第5步接入", color: .orange)
                        SlotRow(title: "3. 扩展插件槽位 (Plugins)", status: "已预留空位", color: .green)
                    }
                    .padding(.top, 6)
                }
                .padding(.horizontal)
                
                Spacer()
            }
            .navigationBarHidden(true)
        }
    }
}

struct SlotRow: View {
    let title: String
    let status: String
    let color: Color
    
    var body: some View {
        HStack {
            Text(title).font(.footnote)
            Spacer()
            Text(status)
                .font(.caption.bold())
                .foregroundColor(color)
        }
    }
}