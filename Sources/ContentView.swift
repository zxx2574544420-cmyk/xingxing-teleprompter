import SwiftUI
import UIKit

/// Hosts the sample-buffer layer in the hierarchy (tiny, bottom corner)
/// so iOS can promote it to Picture in Picture.
struct PiPLayerHost: UIViewRepresentable {
    let controller: PiPController
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .black
        controller.displayLayer.frame = CGRect(x: 0, y: 0, width: 160, height: 107)
        view.layer.addSublayer(controller.displayLayer)
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {
        controller.displayLayer.frame = uiView.bounds
    }
}

struct ContentView: View {
    @StateObject private var engine = PrompterEngine()
    @State private var pip = PiPController()

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 16) {
                    // 编辑文案放最上面、显眼
                    VStack(alignment: .leading, spacing: 8) {
                        Text("✏️ 编辑文案")
                            .font(.title2.bold())
                            .foregroundColor(.orange)
                        TextEditor(text: $engine.script)
                            .font(.title3)
                            .frame(minHeight: 130)
                            .padding(8)
                            .background(Color(.secondarySystemBackground))
                            .cornerRadius(12)
                        Text("当前 \(engine.script.count) 字")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }

                    Button {
                        pip.engine = engine
                        engine.restart()
                        pip.start()
                    } label: {
                        Text(engine.pipActive ? "小窗已悬浮，切相机去拍" : "▶ 开始悬浮小窗")
                            .font(.title3.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)

                    HStack(spacing: 12) {
                        Button(engine.isPlaying ? "⏸ 暂停" : "▶ 继续") { engine.togglePlay() }
                            .frame(maxWidth: .infinity)
                        Button("⏪ 回退一句") { engine.skipSentences(-1) }
                            .frame(maxWidth: .infinity)
                        Button("前进一句 ⏩") { engine.skipSentences(1) }
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .font(.body.bold())

                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            Text("字号")
                            Slider(value: $engine.fontSize, in: 28...72, step: 2)
                            Text("\(Int(engine.fontSize))").frame(width: 36)
                        }
                        HStack {
                            Text("速度")
                            Slider(value: $engine.speed, in: 12...110, step: 2)
                            Text("\(Int(engine.speed))").frame(width: 36)
                        }
                        Picker("底色", selection: $engine.background) {
                            ForEach(PrompterBackground.allCases) { bg in
                                Text(bg.rawValue).tag(bg)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                    .padding()
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(12)

                    Text(engine.status)
                        .font(.callout)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)

                    Text("用法：点开始悬浮 → 小窗浮起后切到原相机/抖音 → 照着念。字幕只在你屏幕上，不会录进视频。小窗可拖动、双指缩放，⏪⏩跳句、⏸暂停。")
                        .font(.footnote)
                        .foregroundColor(.secondary)

                    PiPLayerHost(controller: pip)
                        .frame(width: 320, height: 213)
                        .cornerRadius(8)
                    Text("小窗预览 \(engine.debugInfo)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding()
            }
            .navigationTitle("星星提词器")
            .onAppear {
                pip.engine = engine
                // Simulator self-test: launch with -autoStart to begin
                // rendering immediately so the screenshot shows subtitles.
                if ProcessInfo.processInfo.arguments.contains("-autoStart") {
                    engine.restart()
                    pip.start()
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}
