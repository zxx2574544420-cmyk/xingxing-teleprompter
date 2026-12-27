import Foundation
import Combine
import CoreGraphics

enum PrompterBackground: String, CaseIterable, Identifiable {
    case transparent = "透明底"
    case black = "黑底"
    case white = "白底"
    var id: String { rawValue }
}

/// 小窗大小：标准为默认大小；细长条只露一两行、遮挡最小，是可选项；大窗看得多。
/// preferredContentSize 决定系统窗口尺寸，frameSize 是渲染帧尺寸，
/// 两者同比例，字幕不拉伸。
enum WindowSize: String, CaseIterable, Identifiable {
    case ticker = "细长条"
    case standard = "标准"
    case large = "大窗"
    var id: String { rawValue }
    var preferredSize: CGSize {
        switch self {
        case .ticker: return CGSize(width: 360, height: 90)
        case .standard: return CGSize(width: 300, height: 200)
        case .large: return CGSize(width: 360, height: 240)
        }
    }
    var frameSize: (width: Int, height: Int) {
        switch self {
        case .ticker: return (960, 240)
        case .standard: return (720, 480)
        case .large: return (720, 480)
        }
    }
    var aspect: Double { Double(frameSize.width) / Double(frameSize.height) }
}

/// 跟读方式：语音跟读（念到哪滚到哪）或匀速滚动。
enum FollowMode: String, CaseIterable, Identifiable {
    case voice = "语音跟读"
    case steady = "匀速滚动"
    var id: String { rawValue }
}

final class PrompterEngine: ObservableObject {
    // v19: script/font/background/speed/followMode are written on the
    // main thread (UI) and read on the render queue (drawScript /
    // advance). Concurrent String read/write is a data race that can
    // crash, so the render side reads a lock-protected snapshot that
    // didSet keeps current. offset/voice fields are touched by both
    // threads too (skip/match on main, advance/loop-reset on render);
    // stateLock (recursive: match -> state update) serialises them.
    let stateLock = NSRecursiveLock()
    private var snapScript = ""
    private var snapFontSize: Double = 56
    private var snapSpeed: Double = 1.0
    private var snapBackground: PrompterBackground = .transparent
    private var snapFollowMode: FollowMode = .voice
    private var snapWindowSize: WindowSize = .standard
    func renderSnapshot() -> (script: String, fontSize: Double, speed: Double,
                              background: PrompterBackground, followMode: FollowMode,
                              windowSize: WindowSize) {
        stateLock.lock(); defer { stateLock.unlock() }
        return (snapScript, snapFontSize, snapSpeed, snapBackground, snapFollowMode, snapWindowSize)
    }
    private func updateSnapshot() {
        stateLock.lock()
        snapScript = script; snapFontSize = fontSize; snapSpeed = speed
        snapBackground = background; snapFollowMode = followMode; snapWindowSize = windowSize
        stateLock.unlock()
    }

    @Published var script: String = "" {
        didSet {
            // 超长文案截断：几万字粘进来会让布局/匹配每帧 O(n)，
            // TextEditor 本身也卡。20000 字够念一小时以上。
            if script.count > 20000 { script = String(script.prefix(20000)) }
            // 文案换了跟读位置必须重置，否则 voiceMatchedCount 可能
            // 超过新文案长度，匹配窗口永远为空、跟读钉死不动。
            if script != oldValue {
                stateLock.lock()
                voiceMatchedCount = 0
                voiceTargetOffset = 0
                lastVoiceMatchAt = .distantPast
                stateLock.unlock()
                matchCacheKey = ""
            }
            updateSnapshot()
        }
    }
    @Published var fontSize: Double = 56 { didSet { updateSnapshot() } }
    @Published var speed: Double = 1.0 { didSet { updateSnapshot() } } // v26 倍速 0–2.0，1.0=42pt/s
    @Published var background: PrompterBackground = .transparent { didSet { updateSnapshot() } }
    @Published var followMode: FollowMode = .voice { didSet { updateSnapshot() } }
    @Published var windowSize: WindowSize = .standard { didSet { updateSnapshot() } }
    /// 语音跟读状态/最近识别到的尾巴，显示在界面上让人确认在跟。
    @Published var voiceStatus: String = "语音跟读未启动"
    @Published var isPlaying: Bool = false
    @Published var countdown: Int = 0
    @Published var pipActive: Bool = false
    @Published var status: String = "编辑文案后点开始悬浮"
    @Published var debugInfo: String = "帧 0"
    @Published var diagnostics: String = "诊断：点开始悬浮后显示"

    /// Scroll offset in points, advanced by the PiP render timer.
    var offset: Double = 0
    /// 语音跟读目标位置：识别推进它，渲染时 offset 平滑追过去，
    /// 不会一跳一跳。只前进不后退（念错/识别抖动不回滚）。
    var voiceTargetOffset: Double = 0
    /// 已匹配到的文案字数（归一化后），匹配只在它之后找。
    var voiceMatchedCount: Int = 0
    var lastVoiceMatchAt = Date.distantPast
    private var countdownTimer: Timer?
    // v19: matchRecognized fires on every partial result (several/s);
    // re-normalising the whole script + rebuilding charOffsets each
    // time is O(n) per call. Cache keyed by script hash+count+font.
    private var matchCacheKey = ""
    private var cachedScriptChars: [Character] = []
    private var cachedScriptTokens: [String] = []
    private var cachedCharOffsets: [Double] = []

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
        stateLock.lock()
        offset = 0
        voiceTargetOffset = 0
        voiceMatchedCount = 0
        stateLock.unlock()
        startCountdownThenPlay()
    }

    func currentOffset() -> Double {
        stateLock.lock(); defer { stateLock.unlock() }
        return offset
    }

    /// v25 逐字标记：渲染线程读已念字数（锁保护）。
    func voiceProgress() -> Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return voiceMatchedCount
    }

    /// v25 contextualStrings：只喂当前位置往后约400字的短语块。
    /// 旧版喂整句（截60字）——Apple 期望词/短语，整句稀释权重；
    /// 且念到后面上下文还是开头。6字一块、最多60块。
    func contextualPhrases() -> [String] {
        stateLock.lock(); defer { stateLock.unlock() }
        let chars = Self.normalizeForMatch(script)
        guard !chars.isEmpty else { return [] }
        let start = min(max(0, voiceMatchedCount - 6), chars.count)
        let window = Array(chars[start..<min(chars.count, start + 400)])
        var out: [String] = []
        var i = 0
        while i < window.count && out.count < 60 {
            out.append(String(window[i..<min(window.count, i + 6)]))
            i += 6
        }
        return out
    }

    /// Render-queue loop reset, locked against main-thread skip/match.
    func resetLoopIfNeeded(totalHeight: Double, viewportHeight: Double) {
        stateLock.lock(); defer { stateLock.unlock() }
        if offset > totalHeight + viewportHeight / 2 {
            offset = 0
            voiceTargetOffset = 0
            voiceMatchedCount = 0
        }
    }

    /// Jump by whole sentences. Line height mirrors the PiP renderer.
    func skipSentences(_ delta: Int) {
        stateLock.lock(); defer { stateLock.unlock() }
        let lineHeight = fontSize * 1.35
        let charsPerLine = max(6, Int(Double(windowSize.frameSize.width - 100) / (fontSize * 0.95)))
        var starts: [Double] = []
        var y: Double = 0
        for sentence in sentences {
            starts.append(y)
            let lines = max(1, Int(ceil(Double(sentence.count) / Double(charsPerLine))))
            // v19: renderer gap between sentences is a FULL line;
            // the old +0.4 line made skip targets drift further
            // from the drawn position with every sentence.
            y += Double(lines + 1) * lineHeight
        }
        guard !starts.isEmpty else { return }
        let current = starts.lastIndex(where: { $0 <= offset + 1 }) ?? 0
        let target = min(max(current + delta, 0), starts.count - 1)
        offset = starts[target]
        // Keep voice state in sync or the next match jumps back.
        voiceTargetOffset = offset
        let offs = charOffsets()
        voiceMatchedCount = offs.lastIndex(where: { $0 <= offset + 1 }).map { $0 + 1 } ?? 0
    }

    /// v27 切回跟读时把跟读位置同步到当前滚动处。
    func syncVoiceToOffset() {
        stateLock.lock(); defer { stateLock.unlock() }
        voiceTargetOffset = offset
        let offs = charOffsets()
        voiceMatchedCount = offs.lastIndex(where: { $0 <= offset + 1 }).map { $0 + 1 } ?? 0
    }

    func advance(dt: Double) {
        stateLock.lock(); defer { stateLock.unlock() }
        guard isPlaying, countdown == 0, dt > 0 else { return }
        if snapFollowMode == .voice {
            // v23 灵敏追赶：旧版 max(60, diff*2.5) 追一行要近半秒，
            // 念完一句字幕还停在原地。改指数式快速逼近：
            // 每帧吃掉剩余距离的固定比例（dt 归一），
            // 一行距离约 0.15 秒到位，接近时自然放慢不抖；
            // 距离大时另有高速下限，不拖尾。
            let diff = voiceTargetOffset - offset
            if diff > 0.5 {
                // v24 追赶再加速：一行念完下一行要立刻到中心。
                // 指数系数 10→16（一行距离约 0.09 秒吃掉 76%、
                // 0.15 秒基本到位），高速下限 420→760pt/s，
                // 差两行以上时不拖尾；接近目标仍自然放慢不抖。
                let step = diff * (1 - exp(-dt * 16))
                offset += min(diff, max(step, min(diff, 760 * dt)))
            }
            // v25 没念别自己动：爬行兜底已去掉，没识别到就不滚动。
        } else {
            offset += 42 * snapSpeed * dt // 倍速，0=不动
        }
    }

    // MARK: - 语音跟读匹配

    /// 归一化：去标点空格 + 常见同音字归一（识别同音错字也能对上）。
    static func normalizeForMatch(_ text: String) -> [Character] {
        let homophones: [Character: Character] = [
            "的":"得", "地":"得", "得":"得", "在":"再", "再":"再", "做":"作",
            "作":"作", "是":"事", "事":"事", "市":"事", "他":"她", "她":"她",
            "它":"她", "有":"又", "又":"又", "右":"又", "没":"每", "每":"每",
            "美":"每", "人":"仁", "仁":"仁", "们":"门", "门":"门", "这":"者",
            "者":"者", "个":"各", "各":"各", "来":"莱", "莱":"莱", "到":"道",
            "道":"道", "说":"硕", "硕":"硕", "想":"响", "响":"响", "见":"建",
            "建":"建", "年":"粘", "粘":"粘", "今":"金", "金":"金", "明":"名",
            "名":"名", "朋":"棚", "棚":"棚", "友":"有", "酒":"九", "九":"九",
            "久":"九", "馆":"管", "管":"管", "店":"电", "电":"电", "里":"理",
            "理":"理", "西":"希", "希":"希", "修":"休", "休":"休", "永":"勇",
            "勇":"勇", "跨":"挎", "挎":"挎", "乐":"勒", "勒":"勒", "喝":"和",
            "和":"和", "听":"厅", "厅":"厅", "聊":"辽", "辽":"辽", "坐":"座",
            "座":"座", "欢":"环", "环":"环", "迎":"赢", "赢":"赢", "谢":"些",
            "些":"些", "感":"敢", "敢":"敢", "真":"针", "针":"针", "热":"惹",
            "惹":"惹", "闹":"脑", "脑":"脑", "生":"声", "声":"声", "意":"义",
            "义":"义", "认":"任", "任":"任", "杯":"碑", "碑":"碑", "位":"为",
            "为":"为", "开":"楷", "楷":"楷", "赚":"转", "转":"转", "钱":"前",
            "前":"前", "更":"耕", "耕":"耕", "老":"劳", "劳":"劳", "新":"心",
            "心":"心", "能":"农", "农":"农", "温":"文", "文":"文", "暖":"暖",
            "马":"码", "上":"尚", "尚":"尚", "知":"之", "之":"之", "大":"达",
            "达":"达", "家":"加", "加":"加", "过":"国", "国":"国", "样":"洋",
            "洋":"洋", "实":"时", "时":"时", "现":"线", "线":"线", "目":"木",
            "木":"木", "标":"表", "表":"表", "遇":"玉", "玉":"玉", "如":"入",
            "入":"入", "果":"裹", "裹":"裹", "容":"融", "融":"融", "易":"意",
            "给":"给", "自":"字", "字":"字", "己":"几", "几":"几", "放":"方",
            "方":"方", "松":"送", "送":"送", "机":"鸡", "鸡":"鸡", "会":"汇",
            "汇":"汇", "用":"永", "多":"夺", "夺":"夺", "贵":"桂", "桂":"桂",
            "约":"月", "月":"月", "东":"冬", "冬":"冬", "音":"因", "因":"因",
            "一":"衣", "衣":"衣", "不":"布", "布":"布", "就":"旧", "旧":"旧",
            "直":"值", "值":"值", "支":"之", "持":"迟", "迟":"迟", "望":"忘",
            "忘":"忘", "下":"夏", "夏":"夏", "你":"泥", "泥":"泥", "烧":"稍",
            "稍":"稍", "烤":"考", "考":"考", "精":"经", "经":"经", "酿":"娘",
            "娘":"娘", "调":"条", "条":"条", "聚":"句", "句":"句", "倒":"到",
            "计":"记", "记":"记", "置":"至", "至":"至", "私":"思", "思":"思",
            "信":"心", "留":"流", "流":"流", "哪":"那", "那":"那", "铜":"同",
            "同":"同", "锣":"罗", "罗":"罗", "湾":"弯", "弯":"弯", "定":"订",
            "订":"订", "去":"趣", "趣":"趣", "还":"孩", "孩":"孩"
        ]
        var out: [Character] = []
        for ch in text {
            if ch.isWhitespace || "，。！？!?；;：:、…—·「」『』（）()《》〈〉“”‘’.,'\"".contains(ch) { continue }
            out.append(homophones[ch] ?? ch)
        }
        return out
    }

    /// 每个归一化字对应的滚动 offset（与 PiP 渲染同一套行布局）。
    private func charOffsets() -> [Double] {
        let lineHeight = fontSize * 1.35
        let charsPerLine = max(6, Int(Double(windowSize.frameSize.width - 100) / (fontSize * 0.95)))
        var result: [Double] = []
        var lineIndex = 0
        for sentence in sentences {
            let chars = Array(sentence)
            var pos = 0
            while pos < chars.count {
                let lineEnd = min(pos + charsPerLine, chars.count)
                for i in pos..<lineEnd {
                    let ch = chars[i]
                    if ch.isWhitespace || "，。！？!?；;：:、…—·「」『』（）()《》〈〉“”‘’.,'\"".contains(ch) { continue }
                    result.append(Double(lineIndex) * lineHeight)
                }
                pos = lineEnd
                lineIndex += 1
            }
            lineIndex += 1 // 句间空行，与渲染一致
        }
        return result
    }

    /// 拿识别文本尾巴在文案里模糊找位置，找到就把目标推进去。
    /// 返回是否推进。只前进、窗口有限，念错/串词不会乱跳。
    @discardableResult
    func matchRecognized(_ recognized: String) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        let key = "\(script.hashValue)|\(script.count)|\(fontSize)|\(windowSize.frameSize.width)"
        if key != matchCacheKey {
            matchCacheKey = key
            cachedScriptChars = Self.normalizeForMatch(script)
            cachedScriptTokens = cachedScriptChars.map(Self.pinyinToken)
            cachedCharOffsets = charOffsets()
        }
        let scriptChars = cachedScriptChars
        // v25 只取识别尾部30字归一+转拼音，整段转拼音每 partial 太贵。
        let heard = Self.normalizeForMatch(String(recognized.suffix(30)))
        guard !scriptChars.isEmpty, heard.count >= 2 else { return false }
        // v25 拼音匹配：同音字（酒/九、馆/管…）拼音相同直接对上，
        // 不再靠手写同音表（221字覆盖不全是识别度差的主因之一）。
        let scriptTokens = cachedScriptTokens
        let heardTokens = heard.map(Self.pinyinToken)
        // v23 尾巴缩短 14→8：旧版要念满十几个字尾巴才对得上，
        // 部分结果刚出来时尾巴里还掺着上一句，推进慢半拍。
        // 8 字尾巴对齐的是刚念完的最新几个字，部分结果
        // 一到就能推进。
        let tail = Array(heardTokens.suffix(8))
        let offsets = cachedCharOffsets
        guard offsets.count == scriptChars.count else { return false }
        // v23 窗口放宽：往前 6 字（容识别回退修正）、往后
        // 120 字（念得快/句末一口气念完时不被窗口截住，
        // 旧版 80 字 + 单次 36 字上限，句末要等好几次
        // 部分结果才追上，看着就是卡住）。
        let lo = max(0, voiceMatchedCount - 6)
        let hi = min(scriptChars.count, voiceMatchedCount + 120)
        guard hi > lo else { return false }
        var bestEnd = -1
        var bestScore = 0.0
        // 候选结束位置逐个比：尾巴与文案片段的最长公共子序列占比
        for end in lo...hi {
            // 片段只比尾巴长 3 字：太长时尾巴在片段里处处
            // 都是子序列，多个结束位置同分、对不齐句末。
            let start = max(lo, end - tail.count - 3)
            let segment = Array(scriptTokens[start..<end])
            if segment.isEmpty { continue }
            var score = Double(lcsLength(tail, segment)) / Double(tail.count)
            // v23 尾字对齐加分：结束位置正好是刚念完那个字
            // 的候选优先，句末对齐到真正念到的位置，不停在
            // 靠前的同分位置。模拟验证：逐字喂部分结果，
            // 匹配位置与念到位置零滞后、不超前。
            let tailAligned = end > 0 && scriptTokens[end - 1] == tail[tail.count - 1]
            if tailAligned { score += 0.08 }
            // 同分取最近防重复词误跳；只有尾字对齐的候选
            // 才允许近同分取更靠后的（对齐最新念到的字）。
            if score > bestScore + 0.001
                || (tailAligned && score >= bestScore - 0.02 && end > bestEnd && score >= 0.45) {
                if score > bestScore { bestScore = score }
                bestEnd = end
            }
        }
        // v23 阈值 0.55→0.45 且至少对上 3 个字：同音错字、
        // 漏字时也能推进；3 字下限防短尾巴乱跳。
        guard bestScore >= 0.45, bestScore * Double(tail.count) >= 3 else { return false }
        if bestEnd <= voiceMatchedCount {
            // v23 句末确认：识别尾巴对上的位置没超过已匹配处
            // （念完一句、尾巴还在句内打转），旧版直接返回、
            // 不刷新时间，字幕冻住等 6 秒爬行。现在确认
            // 「念到这里了」就刷新匹配时间，并把目标推到
            // 当前行末尾，下一行立刻往中心走。
            guard bestEnd >= voiceMatchedCount - 6 else { return false }
            lastVoiceMatchAt = Date()
            let lineHeight = fontSize * 1.35
            let idx = min(max(voiceMatchedCount - 1, 0), offsets.count - 1)
            // v25 还没念到本行最后3字就不许切行（尾巴句内打转
            // 旧版直接推下一行，行没念完就跳）。
            var le0 = idx
            while le0 + 1 < offsets.count && offsets[le0 + 1] == offsets[idx] { le0 += 1 }
            if le0 - idx > 2 { return true }
            // v24：确认念完就直接把下一行有字的行推到中心。
            // 句末下一行是句间空行时跳过空行，不让空行
            // 停在中心、下一句还吊在下面等。
            var lineEnd = idx
            while lineEnd + 1 < offsets.count && offsets[lineEnd + 1] == offsets[idx] { lineEnd += 1 }
            let nextOffset = lineEnd + 1 < offsets.count
                ? offsets[lineEnd + 1] : offsets[idx] + lineHeight
            voiceTargetOffset = max(voiceTargetOffset, nextOffset)
            return true
        }
        // 单次最多推进 60 字：串词/背景人声不许一跳半篇，
        // 但一口气念完一整句要一次跟上。
        bestEnd = min(bestEnd, voiceMatchedCount + 60)
        voiceMatchedCount = bestEnd
        lastVoiceMatchAt = Date()
        // v25 最后3字切行：念到本行最后3个字才把下一行推到
        // 中心，此前目标钉在本行不插值滚动（旧版进度开方提前
        // 滚，用户看着行没念完就动、标记对不上）。
        let lineHeight = fontSize * 1.35
        let idx = min(bestEnd - 1, offsets.count - 1)
        var target = offsets[max(0, idx)]
        if idx >= 0 {
            var lineStart = idx
            while lineStart > 0 && offsets[lineStart - 1] == offsets[idx] { lineStart -= 1 }
            var lineEnd = idx
            while lineEnd + 1 < offsets.count && offsets[lineEnd + 1] == offsets[idx] { lineEnd += 1 }
            let lineCount = max(1, lineEnd - lineStart + 1)
            let remaining = lineEnd - idx // 本行还没念的字数（不含当前字）
            let nextOffset = lineEnd + 1 < offsets.count
                ? offsets[lineEnd + 1] : offsets[idx] + lineHeight
            // remaining<=2 即当前字已进入本行最后3字；短行(<=3字)
            // 念完才切，避免整行没露面就被推走。
            if remaining <= 2 && (lineCount > 3 || remaining == 0) {
                target = nextOffset
            }
        }
        // v23 文末：念到最后几个字，目标直接推过文末，
        // 不停在最后一行等爬行/循环重置。
        if bestEnd >= scriptChars.count - 2 {
            target = max(target, (offsets.last ?? 0) + lineHeight * 2)
        }
        voiceTargetOffset = max(voiceTargetOffset, target)
        return true
    }

    /// 单字转无声调拼音（非汉字原样小写）。多音字取默认音，
    /// 仍比逐字硬对宽容得多。
    static func pinyinToken(_ ch: Character) -> String {
        let mutable = NSMutableString(string: String(ch))
        if CFStringTransform(mutable, nil, kCFStringTransformMandarinLatin, false) {
            CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
            let t = (mutable as String).replacingOccurrences(of: " ", with: "")
                .lowercased()
            if !t.isEmpty { return t }
        }
        return String(ch).lowercased()
    }

    private func lcsLength<T: Equatable>(_ a: [T], _ b: [T]) -> Int {
        if a.isEmpty || b.isEmpty { return 0 }
        var prev = [Int](repeating: 0, count: b.count + 1)
        var cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            for j in 1...b.count {
                cur[j] = a[i - 1] == b[j - 1] ? prev[j - 1] + 1 : max(prev[j], cur[j - 1])
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }
}
