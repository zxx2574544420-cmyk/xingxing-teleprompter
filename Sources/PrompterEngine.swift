import Foundation
import Combine

enum PrompterBackground: String, CaseIterable, Identifiable {
    case transparent = "透明底"
    case black = "黑底"
    case white = "白底"
    var id: String { rawValue }
}

final class PrompterEngine: ObservableObject {
    @Published var script: String = "永修跨年还没定去哪？铜锣湾西西里，炭火烧烤、精酿调酒，朋友小聚倒计时。位置不多，私信留座。"
    @Published var fontSize: Double = 44
    @Published var speed: Double = 42          // points per second in PiP space
    @Published var background: PrompterBackground = .transparent
    @Published var isPlaying: Bool = false
    @Published var countdown: Int = 0
    @Published var pipActive: Bool = false
    @Published var status: String = "编辑文案后点开始悬浮"
    @Published var debugInfo: String = "帧 0"
    @Published var diagnostics: String = "诊断：点开始悬浮后显示"

    /// Scroll offset in points, advanced by the PiP render timer.
    var offset: Double = 0
    private var countdownTimer: Timer?

    var sentences: [String] {
        let separators = CharacterSet(charactersIn: "。！？!?；;\n")
        return script.components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    func startCountdownThenPlay() {
        countdownTimer?.invalidate()
        countdown = 3
        isPlaying = false
        status = "倒计时 3 秒后开始滚动"
        // v14: .common mode so the countdown keeps ticking during
        // scroll tracking and right after switching apps.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            self.countdown -= 1
            if self.countdown <= 0 {
                timer.invalidate()
                self.isPlaying = true
                self.status = "滚动中，切到相机也能看"
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        countdownTimer = timer
    }

    func togglePlay() {
        if countdown > 0 { countdownTimer?.invalidate(); countdown = 0 }
        isPlaying.toggle()
        status = isPlaying ? "滚动中" : "已暂停"
    }

    func restart() {
        offset = 0
        startCountdownThenPlay()
    }

    /// Jump by whole sentences. Line height mirrors the PiP renderer.
    func skipSentences(_ delta: Int) {
        let lineHeight = fontSize * 1.35
        let charsPerLine = max(6, Int(660 / (fontSize * 0.95)))
        var starts: [Double] = []
        var y: Double = 0
        for sentence in sentences {
            starts.append(y)
            let lines = max(1, Int(ceil(Double(sentence.count) / Double(charsPerLine))))
            y += Double(lines) * lineHeight + lineHeight * 0.4
        }
        guard !starts.isEmpty else { return }
        let current = starts.lastIndex(where: { $0 <= offset + 1 }) ?? 0
        let target = min(max(current + delta, 0), starts.count - 1)
        offset = starts[target]
    }

    func advance(dt: Double) {
        guard isPlaying, countdown == 0 else { return }
        offset += speed * dt
    }
}
