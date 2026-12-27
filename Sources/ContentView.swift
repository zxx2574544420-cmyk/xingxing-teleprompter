import SwiftUI
import AVFoundation
import QuartzCore
import UIKit

/// Hosts the sample-buffer layer in the hierarchy so iOS can promote
/// it to Picture in Picture. This is also the on-screen preview:
/// what you see here is exactly what the floating window shows.
/// Host view that keeps the display layer sized to its bounds on EVERY
/// layout pass. The old version set the layer frame in updateUIView,
/// which SwiftUI calls before layout with bounds == .zero and does not
/// reliably call again when only the size changes — so the layer stayed
/// 0x0 and the preview (and PiP, which derives its size from the layer)
/// rendered black even though frames were enqueued (v3 bug:
/// "帧 1332 丢 0 layer:rendering" but all black).
final class PiPHostView: UIView {
    var displayLayer: AVSampleBufferDisplayLayer? {
        didSet {
            guard oldValue !== displayLayer else { return }
            if oldValue?.superlayer === layer {
                oldValue?.removeFromSuperlayer()
            }
            if let displayLayer, displayLayer.superlayer !== layer {
                layer.addSublayer(displayLayer)
            }
            setNeedsLayout()
        }
    }
    override var intrinsicContentSize: CGSize {
        CGSize(width: 360, height: 90)
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        // Never leave the layer at zero size: fall back to 3:2.
        // Only assign on change, without implicit animation, so this
        // can never feed back into another layout pass.
        let rect = bounds.width > 1 && bounds.height > 1
            ? bounds
            : CGRect(x: 0, y: 0, width: 360, height: 90)
        guard let displayLayer, displayLayer.frame != rect else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = rect
        CATransaction.commit()
    }
}

struct PiPLayerHost: UIViewRepresentable {
    let controller: PiPController
    func makeUIView(context: Context) -> PiPHostView {
        let view = PiPHostView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.displayLayer = controller.displayLayer
        controller.sourceView = view
        return view
    }
    func updateUIView(_ uiView: PiPHostView, context: Context) {
        if uiView.displayLayer !== controller.displayLayer {
            uiView.displayLayer = controller.displayLayer
        }
        if controller.sourceView !== uiView {
            controller.sourceView = uiView
        }
        uiView.setNeedsLayout()
    }
    // v11: intentionally do NOT clear controller.sourceView on
    // dismantle — SwiftUI can dismantle/recreate representables when
    // the scene backgrounds, and the video-call content source must
    // keep pointing at a live view or the floating window dies.
    static func dismantleUIView(_ uiView: PiPHostView, coordinator: ()) {}
}

/// UI 与网页空间版一致的简洁版式：
/// 顶部显眼「编辑文案」大按钮（字数+首句，点开编辑）→ 跟读方式/滚动速度
/// → 开始悬浮大按钮 → 悬浮小窗调节（默认折叠）。
/// 控制区可收起，只留底部把手（▶ 快速开始 + 展开控制）。
/// 深色简洁，橙色主按钮。渲染链路（v3 IOSurface 修复）不在此文件，未改动。
struct ContentView: View {
    @StateObject private var engine = PrompterEngine()
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var pip = PiPController()
    @State private var showEditor = false
    @State private var panelExpanded = true
    @State private var adjustExpanded = false

    private var firstSentence: String {
        engine.sentences.first ?? "（暂无文案，点这里编辑）"
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 10) {
                header
                preview
                Spacer(minLength: 4)
                controlPanel
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
        .preferredColorScheme(.dark)
        .onChange(of: scenePhase) { phase in
            // v14: entering background renews the fallback background
            // task and refreshes diagnostics; returning refreshes the
            // diagnostic line so it is not stale after Camera.
            pip.sceneDidChange(background: phase == .background)
        }
        .sheet(isPresented: $showEditor) { editorSheet }
        .onAppear {
            // Default background is already .transparent in the
            // engine; do not force it here — onAppear can refire
            // (sheet/scene) and would silently undo the user's pick.
            pip.engine = engine
            pip.applyWindowSize(engine.windowSize)
            pip.applyBackground(engine.background)
            // Simulator self-test: launch with -autoStart to begin
            // rendering immediately so the screenshot shows subtitles.
            // Panel stays expanded so the screenshot also shows the UI.
            if ProcessInfo.processInfo.arguments.contains("-autoStart") {
                engine.restart()
                pip.start()
            }
        }
    }

    // MARK: - Header + preview

    private var header: some View {
        HStack {
            Text("星星提词器")
                .font(.headline)
                .foregroundColor(.white)
            Spacer()
            Text(engine.status)
                .font(.footnote)
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
    }

    private var preview: some View {
        VStack(spacing: 4) {
            PiPLayerHost(controller: pip)
                .aspectRatio(engine.windowSize.aspect, contentMode: .fit)
                .frame(maxWidth: .infinity)
                // 预览衬底纯黑衬字幕。系统 PiP 窗口自带深色底衬，
                // 透明底帧的 alpha 会被系统填色（真机已证），
                // 细长条把遮挡压到最小。
                .background(Color.black)
                .cornerRadius(12)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.white.opacity(0.15), lineWidth: 1)
                )
            HStack {
                Text("小窗预览")
                Spacer()
            }
            .font(.caption2)
            .foregroundColor(.secondary)
        }
    }

    // MARK: - Control panel (collapsible, bottom handle)

    private var controlPanel: some View {
        VStack(spacing: 0) {
            handleBar
            if panelExpanded {
                ScrollView {
                    VStack(spacing: 12) {
                        editScriptButton
                        followModeRow
                        speedRow
                        startButton
                        adjustSection
                    }
                    .padding(.horizontal, 2)
                    .padding(.bottom, 10)
                }
                .frame(maxHeight: 470)
            }
        }
        .padding(.horizontal, 12)
        .background(Color.white.opacity(0.07))
        .cornerRadius(18)
        .padding(.bottom, 8)
        .animation(.easeInOut(duration: 0.22), value: panelExpanded)
    }

    /// 底部把手：点按或上下滑收起/展开控制区。
    /// 收起后只留这一行：▶ 快速开始 + 展开控制。
    private var handleBar: some View {
        HStack(spacing: 12) {
            if !panelExpanded {
                Button {
                    startFloating(collapsePanel: false)
                } label: {
                    Image(systemName: "play.fill")
                        .font(.body.bold())
                        .foregroundColor(.white)
                        .frame(width: 40, height: 32)
                        .background(Color.orange)
                        .cornerRadius(9)
                }
                Text(engine.pipActive ? "小窗已悬浮，切相机去拍" : "展开控制")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Capsule()
                .fill(Color.white.opacity(0.35))
                .frame(width: 44, height: 5)
            Spacer()
            if !panelExpanded {
                // Balance the quick-start button so the handle stays centred.
                Color.clear.frame(width: 40, height: 32)
            }
        }
        .frame(height: 36)
        .contentShape(Rectangle())
        .onTapGesture { panelExpanded.toggle() }
        .gesture(
            DragGesture(minimumDistance: 18)
                .onEnded { value in
                    if value.translation.height > 24 {
                        panelExpanded = false
                    } else if value.translation.height < -24 {
                        panelExpanded = true
                    }
                }
        )
    }

    // MARK: - 编辑文案大按钮（顶部、显眼，字数+首句，点开编辑）

    private var editScriptButton: some View {
        Button {
            showEditor = true
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text("✏️ 编辑文案")
                        .font(.title3.bold())
                        .foregroundColor(.orange)
                    Spacer()
                    Text("\(engine.script.count) 字")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.footnote.bold())
                        .foregroundColor(.secondary)
                }
                Text(engine.script.isEmpty ? "点这里粘贴文案" : firstSentence)
                    .font(.subheadline)
                    .foregroundColor(.white.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(Color.orange.opacity(0.14))
            .cornerRadius(14)
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(Color.orange.opacity(0.55), lineWidth: 1.5)
            )
        }
        .buttonStyle(.plain)
    }

    private var editorSheet: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 10) {
                if engine.script.isEmpty {
                    Text("把文案粘贴到下面")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                TextEditor(text: $engine.script)
                    .font(.title3)
                    .padding(8)
                    .background(Color.white.opacity(0.08))
                    .cornerRadius(12)
                Text("当前 \(engine.script.count) 字")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                Spacer()
            }
            .padding()
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("编辑文案")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showEditor = false }
                        .font(.body.bold())
                        .foregroundColor(.orange)
                }
            }
        }
        .navigationViewStyle(.stack)
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
    }

    // MARK: - 跟读方式 / 滚动速度

    private var followModeRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("跟读方式", selection: $engine.followMode) {
                ForEach(FollowMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: engine.followMode) { mode in
                pip.engine = engine
                pip.setFollowMode(mode)
            }
            Text(engine.followMode == .voice
                 ? "语音跟读：念到哪字幕滚到哪（同音字也能对上）。\(engine.voiceStatus)"
                 : "匀速滚动：按下面速度自己滚。")
                .font(.caption)
                .foregroundColor(.secondary)
            // 底色放主面板显眼处。
            Picker("底色", selection: $engine.background) {
                ForEach(PrompterBackground.allCases) { bg in
                    Text(bg.rawValue).tag(bg)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: engine.background) { bg in
                pip.engine = engine
                pip.applyBackground(bg)
            }
            if engine.background == .transparent {
                Text("系统小窗不能全透明，透明底已做半透明，字幕照样看得清。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            // 小窗大小显眼可选，默认标准；细长条只露一两行、遮挡最小。
            Picker("小窗大小", selection: $engine.windowSize) {
                ForEach(WindowSize.allCases) { size in
                    Text(size.rawValue).tag(size)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: engine.windowSize) { size in
                pip.engine = engine
                pip.applyWindowSize(size)
            }
            Text(engine.windowSize == .ticker
                 ? "细长条：只露一两行，拖到镜头下方遮挡最小。切换大小后重新开始悬浮生效。"
                 : "切换大小后重新开始悬浮生效，小窗也可双指缩放。")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    private var speedRow: some View {
        HStack(spacing: 10) {
            Text("滚动速度")
                .font(.subheadline)
                .foregroundColor(.white)
            Slider(value: $engine.speed, in: 0...2, step: 0.1)
                .tint(.orange)
            Text(String(format: "%.1f×", engine.speed))
                .font(.subheadline.monospacedDigit())
                .foregroundColor(.secondary)
                .frame(width: 34, alignment: .trailing)
        }
    }

    // MARK: - 开始悬浮大按钮

    private var startButton: some View {
        Button {
            startFloating(collapsePanel: true)
        } label: {
            Text(engine.pipActive ? "小窗已悬浮，切相机去拍" : "▶ 开始悬浮小窗")
                .font(.title3.bold())
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
                .background(Color.orange)
                .cornerRadius(14)
        }
        .buttonStyle(.plain)
    }

    private func startFloating(collapsePanel: Bool) {
        // 空文案别悬浮：小窗只有占位字、跟读无从匹配，
        // 直接打开编辑页让用户粘贴。
        if engine.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            panelExpanded = true
            showEditor = true
            return
        }
        pip.engine = engine
        engine.restart()
        pip.start()
        if collapsePanel {
            // 手动开始后收起控制区，只留底部把手，方便切相机。
            panelExpanded = false
        }
    }

    // MARK: - 悬浮小窗调节（默认折叠）

    private var adjustSection: some View {
        DisclosureGroup(isExpanded: $adjustExpanded) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Text("小窗字号")
                        .font(.subheadline)
                    Slider(value: $engine.fontSize, in: 28...72, step: 2)
                        .tint(.orange)
                    Text("\(Int(engine.fontSize))")
                        .font(.subheadline.monospacedDigit())
                        .foregroundColor(.secondary)
                        .frame(width: 34, alignment: .trailing)
                }
                HStack(spacing: 10) {
                    Text("小窗速度")
                        .font(.subheadline)
                    Slider(value: $engine.speed, in: 0...2, step: 0.1)
                        .tint(.orange)
                    Text(String(format: "%.1f×", engine.speed))
                        .font(.subheadline.monospacedDigit())
                        .foregroundColor(.secondary)
                        .frame(width: 34, alignment: .trailing)
                }
                HStack(spacing: 10) {
                    Button("⏪ 回退一句") { engine.skipSentences(-1) }
                        .frame(maxWidth: .infinity)
                    Button(engine.isPlaying ? "⏸ 暂停" : "▶ 继续") { engine.togglePlay() }
                        .frame(maxWidth: .infinity)
                    Button("前进一句 ⏩") { engine.skipSentences(1) }
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .font(.subheadline.bold())
                .tint(.orange)

                Text(engine.diagnostics)
                    .font(.caption2)
                    .foregroundColor(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                Text("调试：\(engine.debugInfo)")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Text("用法：点开始悬浮 → 小窗浮起后切到原相机/抖音 → 照着念。字幕只在你屏幕上，不会录进视频。小窗可拖动、双指缩放，⏪⏩跳句、⏸暂停。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.top, 10)
        } label: {
            Text("悬浮小窗调节")
                .font(.subheadline.bold())
                .foregroundColor(.white)
        }
        .tint(.orange)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.white.opacity(0.05))
        .cornerRadius(12)
    }
}
