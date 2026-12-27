import AVFoundation
import AVKit
import Speech
import Combine
import UIKit

/// Call-style Picture in Picture: renders the scrolling script into an
/// AVSampleBufferDisplayLayer. Unlike a web video PiP, this keeps showing
/// over the system Camera / Douyin because iOS treats it like a video call.
///
/// Rendering follows Apple's sample-buffer PiP pattern:
/// - pixel buffers come from a CVPixelBufferPool WITH IOSurface backing.
///   The PiP window is composited by a system process, so buffers without
///   an IOSurface cannot be read there and the window stays black even
///   though frames are enqueued (v1/v2 bug).
/// - frames are only enqueued while the layer `isReadyForMoreMediaData`,
///   driven by `requestMediaDataWhenReady(on:using:)`.
/// - PTS is a simple frame counter (frameIndex / 30) against a timebase
///   that starts at zero with rate 1, so timing can never drift into the
///   future.
/// View backed directly by an AVSampleBufferDisplayLayer, as Apple's
/// video-call PiP sample requires for the content view controller.
final class SampleBufferView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var sampleBufferDisplayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }
}

final class PiPController: NSObject, ObservableObject {
    /// Inline preview layer (hosted by PiPLayerHost in the app UI).
    let displayLayer = AVSampleBufferDisplayLayer()
    /// Call-style PiP content: frames are ALSO enqueued into this view's
    /// layer, which lives inside AVPictureInPictureVideoCallViewController.
    /// The old ContentSource(sampleBufferDisplayLayer:playbackDelegate:)
    /// is PLAYBACK-style PiP: iOS pauses/hides it when the Camera app
    /// opens, exactly like a web video PiP (v6 bug: window fine on the
    /// home screen, gone over Camera). The video-call content source
    /// (activeVideoCallSourceView + VideoCallViewController) is the
    /// FaceTime-style window that stays over Camera/Douyin.
    let callView = SampleBufferView()
    private var callLayer: AVSampleBufferDisplayLayer { callView.sampleBufferDisplayLayer }
    private var callViewController: AVPictureInPictureVideoCallViewController?
    /// Inline source view (preview host); set by PiPLayerHost.
    /// STRONG reference (v11): SwiftUI may dismantle the representable
    /// when the scene backgrounds; a weak sourceView would deallocate
    /// and the video-call content source would point at a dead view,
    /// killing the floating window. Samples keep the source view alive
    /// for the whole call.
    var sourceView: UIView?
    private var pipController: AVPictureInPictureController?
    private var renderSynchronizer: AVSampleBufferRenderSynchronizer?
    /// Below iOS 18 only. Kept here so no code ever reads or writes
    /// `displayLayer.controlTimebase` on the iOS 18+ synchronizer path.
    private var legacyTimebase: CMTimebase?
    private var silentPlayer: AVAudioPlayer?
    /// Real microphone capture (buffers discarded). A silent playback
    /// player alone does NOT make iOS treat this as an active call:
    /// when Camera starts, the playback session is interrupted, the
    /// app suspends, frames stop and the PiP window vanishes (v8).
    /// Known teleprompter apps that float over Camera keep an actual
    /// input running (voice-follow), which is what survives.
    private let audioEngine = AVAudioEngine()
    private var micCaptureRunning = false
    private var lastError = ""
    // 语音跟读：与保活共用同一个 audioEngine 的 tap，不另开麦克风，
    // 切相机时相机抢麦走原有中断恢复路径，识别任务随之重建。
    private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var speechWanted = false
    private var speechRestartCount = 0
    // v16: generation token + backoff. cancel() itself fires the
    // result handler with an error, which used to schedule another
    // restart, doubling every time (restart storm when Camera holds
    // the mic or the on-device model is missing).
    private var speechGeneration = 0
    private var speechBackoff: TimeInterval = 0.4
    private var speechNextRetry = Date.distantPast
    private var speechUseOnDevice = false // v25 默认云端
    // v27 云端任务正常到时/无语音也会报错，旧版一报错就永久降本地，
    // 云端只用第一次。连续2次无结果报错才降本地，本地再报错切回云端。
    private var speechCloudErrorStreak = 0
    private var audioConverter: AVAudioConverter?
    private var converterOutFormat: AVAudioFormat?
    private var suppressModeChange = false
    private let requestLock = NSLock()
    private func currentRequest() -> SFSpeechAudioBufferRecognitionRequest? {
        requestLock.lock(); defer { requestLock.unlock() }
        return recognitionRequest
    }
    private func setRequest(_ r: SFSpeechAudioBufferRecognitionRequest?) {
        requestLock.lock(); recognitionRequest = r; requestLock.unlock()
    }

    weak var engine: PrompterEngine?

    // v21: frame size follows the window-size option (standard default
    // 720x480; ticker is an option, not the default). Mutated on main (applyWindowSize), read on renderQueue;
    // dimsLock serialises dims + pool + formatDescription swaps.
    private let dimsLock = NSLock()
    private var _width = 720
    private var _height = 480
    private var width: Int { dimsLock.lock(); defer { dimsLock.unlock() }; return _width }
    private var height: Int { dimsLock.lock(); defer { dimsLock.unlock() }; return _height }
    private var currentWindowSize: WindowSize = .standard
    private let fps: Int32 = 30

    private let renderQueue = DispatchQueue(label: "com.xingxing.teleprompter.render", qos: .userInteractive)
    private var pixelBufferPool: CVPixelBufferPool?
    private var formatDescription: CMVideoFormatDescription?
    private var frameIndex: Int64 = 0
    private var lastTick: Date?
    private var rendering = false
    private var pumpTimer: DispatchSourceTimer?
    // v19: single-flight guard for pumpFrames scheduling. Every pump
    // that found the next frame not due scheduled ANOTHER asyncAfter
    // chain, and the 30fps timer kept adding chains — after a minute
    // thousands of chains were firing just to check the clock.
    private var pumpScheduled = false
    private var pipRetryGeneration = 0
    private var interruptionCount = 0
    private var interruptionActive = false
    private var floatingWanted = false
    private var startFailureCount = 0
    private var diagnosticsTimer: Timer?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var poolFailures = 0
    // v14 layout/attr caches (renderQueue only): drawScript used to
    // re-split the script, rebuild fonts/paragraph/shadow and create a
    // colour space on EVERY frame at 30fps.
    private var cachedLayoutKey = ""
    private var cachedLines: [String] = []
    private var cachedLineIndices: [[Int]] = [] // v25 每行每字的归一化序号，标点为-1
    private var cachedTotalHeight: Double = 0
    private var cachedAttrsKey = ""
    private var cachedAttrs: [String: [NSAttributedString.Key: Any]] = [:]
    private static let colorSpace = CGColorSpaceCreateDeviceRGB()

    // Debug counters, surfaced in the preview label once a second.
    private var framesEnqueued = 0
    private var framesDropped = 0
    private var lastDebugUpdate = Date()

    override init() {
        super.init()
        // Launch must never depend on PiP setup succeeding. v4 created
        // the render synchronizer AND set a controlTimebase on the layer
        // right here in init; Apple forbids that combination (once the
        // renderer joins a synchronizer, the synchronizer owns timing),
        // and the app crashed on launch before showing any UI. Init now
        // only touches plain layer properties; all timing / PiP setup is
        // deferred to setupIfNeeded() on the first start() tap.
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.clear.cgColor
        displayLayer.isOpaque = false
        // Non-zero default size so PiP knows the aspect ratio even before
        // the preview host lays out (a 0x0 layer renders black).
        displayLayer.frame = CGRect(x: 0, y: 0, width: 300, height: 200)
        callLayer.videoGravity = .resizeAspect
        callLayer.backgroundColor = UIColor.clear.cgColor
        callLayer.isOpaque = false
        callView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        observeAudioInterruptions()
    }

    private var didSetup = false

    /// One-time, deferred setup. Exactly ONE timing owner:
    /// - iOS 18+: sampleBufferRenderer joins a render synchronizer.
    ///   `controlTimebase` is never touched on this path — not even
    ///   setting it to nil. v5 did exactly that after addRenderer and
    ///   crashed in setupIfNeeded with NSInternalInconsistencyException
    ///   ("control timebase can not be changed after ... added to a
    ///   synchronizer"), confirmed by the simulator self-test log.
    /// - below iOS 18: layer controlTimebase, no synchronizer.
    private func setupIfNeeded() {
        guard !didSetup else { return }
        didSetup = true

        if #available(iOS 18.0, *) {
            let synchronizer = AVSampleBufferRenderSynchronizer()
            synchronizer.addRenderer(displayLayer.sampleBufferRenderer)
            synchronizer.addRenderer(callLayer.sampleBufferRenderer)
            synchronizer.setRate(0, time: .zero)
            renderSynchronizer = synchronizer
        } else {
            var timebase: CMTimebase?
            CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault,
                                            sourceClock: CMClockGetHostTimeClock(),
                                            timebaseOut: &timebase)
            if let timebase {
                CMTimebaseSetTime(timebase, time: .zero)
                CMTimebaseSetRate(timebase, rate: 0)
                legacyTimebase = timebase
                displayLayer.controlTimebase = timebase
                callLayer.controlTimebase = timebase
            }
        }

        if pixelBufferPool == nil {
            makePixelBufferPool()
        }

        if pipController == nil,
           AVPictureInPictureController.isPictureInPictureSupported() {
            let callVC = AVPictureInPictureVideoCallViewController()
            // Window size in points from the size option (standard
            // 300x200 default); frame buffer scales into it, same ratio.
            callVC.preferredContentSize = currentWindowSize.preferredSize
            // 透明底必须真透明：callVC/callView 若刷黑，帧再透明
            // PiP 合成出来也是黑底（之前透明底看着像黑底的原因）。
            callVC.view.backgroundColor = .clear
            callVC.view.isOpaque = false
            callView.backgroundColor = .clear
            callView.isOpaque = false
            // v11: do NOT set callVC.view.bounds manually — the system
            // sizes the PiP window from preferredContentSize and the
            // callView edge constraints; a hand-set bounds fights both.
            callView.translatesAutoresizingMaskIntoConstraints = false
            callVC.view.addSubview(callView)
            NSLayoutConstraint.activate([
                callView.leadingAnchor.constraint(equalTo: callVC.view.leadingAnchor),
                callView.trailingAnchor.constraint(equalTo: callVC.view.trailingAnchor),
                callView.topAnchor.constraint(equalTo: callVC.view.topAnchor),
                callView.bottomAnchor.constraint(equalTo: callVC.view.bottomAnchor)
            ])
            clearSystemBackdrop(in: callVC.view)
            callVC.view.alpha = currentBackground == .transparent ? 0.6 : 1.0
            callViewController = callVC
            let source: AVPictureInPictureController.ContentSource
            if let sourceView {
                source = AVPictureInPictureController.ContentSource(
                    activeVideoCallSourceView: sourceView,
                    contentViewController: callVC)
            } else {
                // No inline host yet (simulator self-test): playback-style
                // fallback so PiP can still be created.
                source = AVPictureInPictureController.ContentSource(
                    sampleBufferDisplayLayer: displayLayer, playbackDelegate: self)
            }
            let controller = AVPictureInPictureController(contentSource: source)
            controller.delegate = self
            controller.requiresLinearPlayback = true
            controller.canStartPictureInPictureAutomaticallyFromInline = true
            pipController = controller
        }
    }

    var isSupported: Bool { pipController != nil }
    var isActive: Bool { pipController?.isPictureInPictureActive ?? false }

    /// v20 透明底查因：帧本身真 alpha（32BGRA premultiplied +
    /// context.clear），callVC/callView/layer 也全 clear 非不透明，
    /// 但真机小窗仍是深灰底——系统 PiP 窗口自带底衬材质，alpha
    /// 区域被它填色，公开 API 无开关。能做的是把 callVC.view 里
    /// 系统加的底衬子视图背景一并清掉再试；若系统仍填底，
    /// 细长条把遮挡压到最小。绝不承诺真透明。
    private func clearSystemBackdrop(in view: UIView) {
        view.backgroundColor = .clear
        view.isOpaque = false
        view.layer.backgroundColor = UIColor.clear.cgColor
        view.layer.isOpaque = false
        // v22: direct plain-UIView subviews only. Deep recursion
        // also cleared backgrounds inside system-added controls,
        // which can blank PiP chrome the system put there.
        for sub in view.subviews where sub !== callView && type(of: sub) == UIView.self {
            sub.backgroundColor = .clear
            sub.isOpaque = false
            sub.layer.backgroundColor = UIColor.clear.cgColor
            sub.layer.isOpaque = false
        }
    }

    // v21 transparent attempt: frame alpha alone is filled by the
    // system PiP backdrop. The remaining public lever is the alpha
    // of the whole call content view, which the system may composite
    // over the app behind. Text dims with it, so keep it moderate
    // (0.6) and rely on heavy font + shadow. Black/white = opaque.
    private var currentBackground: PrompterBackground = .transparent
    func applyBackground(_ bg: PrompterBackground) {
        currentBackground = bg
        callViewController?.view.alpha = bg == .transparent ? 0.6 : 1.0
    }

    /// 小窗大小切换：preferredContentSize + 帧尺寸/像素池联动。
    /// PiP 已悬浮时系统未必立刻改窗，重新开始悬浮必生效。
    func applyWindowSize(_ size: WindowSize) {
        currentWindowSize = size
        callViewController?.preferredContentSize = size.preferredSize
        if let callVC = callViewController { clearSystemBackdrop(in: callVC.view) }
        let fs = size.frameSize
        dimsLock.lock()
        let changed = _width != fs.width || _height != fs.height
        if changed {
            _width = fs.width; _height = fs.height
            pixelBufferPool = nil
            formatDescription = nil
        }
        dimsLock.unlock()
        if changed {
            renderQueue.async { [weak self] in
                guard let self else { return }
                self.cachedLayoutKey = ""
                self.flushRemovingImage()
            }
            if didSetup { makePixelBufferPool() }
        }
        updateDiagnostics()
    }

    // MARK: - Queue API (sampleBufferRenderer on iOS 18+, layer below)
    // The layer queue methods are deprecated from iOS 18 in favour of
    // `displayLayer.sampleBufferRenderer`; the old Swift name
    // `requestMediaDataWhenReadyOnQueue(_:usingBlock:)` no longer compiles.
    // Deployment target is iOS 16, so route through these helpers.
    // Timing: iOS 18+ is owned solely by the render synchronizer;
    // below iOS 18 by `legacyTimebase`. Never touch
    // `displayLayer.controlTimebase` on the synchronizer path.

    private func requestFramesWhenReady() {
        if #available(iOS 18.0, *) {
            callLayer.sampleBufferRenderer.requestMediaDataWhenReady(on: renderQueue) { [weak self] in
                self?.pumpFrames()
            }
        } else {
            callLayer.requestMediaDataWhenReady(on: renderQueue) { [weak self] in
                self?.pumpFrames()
            }
        }
    }

    private var readyForMoreMediaData: Bool {
        // Either layer draining is enough to produce a frame; if the
        // call layer stalls (PiP not up yet) the preview must not
        // freeze, and vice versa.
        if #available(iOS 18.0, *) {
            return callLayer.sampleBufferRenderer.isReadyForMoreMediaData
                || displayLayer.sampleBufferRenderer.isReadyForMoreMediaData
        }
        return callLayer.isReadyForMoreMediaData || displayLayer.isReadyForMoreMediaData
    }

    private func flushRemovingImage() {
        if #available(iOS 18.0, *) {
            displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true,
                                                    completionHandler: nil)
            callLayer.sampleBufferRenderer.flush(removingDisplayedImage: true,
                                                 completionHandler: nil)
        } else {
            displayLayer.flushAndRemoveImage()
            callLayer.flushAndRemoveImage()
        }
    }

    private var renderingFailed: Bool {
        if #available(iOS 18.0, *) {
            return callLayer.sampleBufferRenderer.status == .failed
        }
        return callLayer.status == .failed
    }

    private var renderingStatusText: String {
        let status: AVQueuedSampleBufferRenderingStatus
        let error: Error?
        if #available(iOS 18.0, *) {
            status = callLayer.sampleBufferRenderer.status
            error = callLayer.sampleBufferRenderer.error
        } else {
            status = callLayer.status
            error = callLayer.error
        }
        switch status {
        case .unknown: return "unknown"
        case .rendering: return "rendering"
        case .failed: return "failed:\(error?.localizedDescription ?? "?")"
        @unknown default: return "?"
        }
    }

    private func enqueueFrame(_ sample: CMSampleBuffer) {
        // v10: never enqueue into a renderer that is not ready. The
        // inline preview layer stops draining once PiP floats (system
        // placeholder); blindly enqueueing into it fills its queue,
        // flips it to .failed and can stall the shared synchronizer,
        // freezing/killing the PiP window. Call layer always gets the
        // frame; preview only while it is actually draining.
        // v19: call layer gets the same ready-guard as preview. It
        // used to be enqueued blindly; while PiP is not up its queue
        // can fill, flip to .failed and stall the shared synchronizer.
        if #available(iOS 18.0, *) {
            if callLayer.sampleBufferRenderer.isReadyForMoreMediaData {
                callLayer.sampleBufferRenderer.enqueue(sample)
            }
            if displayLayer.sampleBufferRenderer.isReadyForMoreMediaData {
                displayLayer.sampleBufferRenderer.enqueue(sample)
            }
        } else {
            if callLayer.isReadyForMoreMediaData {
                callLayer.enqueue(sample)
            }
            if displayLayer.isReadyForMoreMediaData {
                displayLayer.enqueue(sample)
            }
        }
    }

    func start() {
        speechUseOnDevice = false; speechCloudErrorStreak = 0 // 每次悬浮先试云端
        setupIfNeeded()
        speechWanted = engine?.followMode == .voice
        if speechWanted {
            SFSpeechRecognizer.requestAuthorization { [weak self] status in
                DispatchQueue.main.async {
                    guard let self else { return }
                    switch status {
                    case .authorized:
                        self.engine?.voiceStatus = "语音跟读已授权，念到哪滚到哪"
                        if self.floatingWanted { self.startSpeechRecognition() }
                    case .denied, .restricted:
                        self.speechWanted = false
                        self.suppressModeChange = true
                        self.engine?.followMode = .steady
                        self.engine?.voiceStatus = "语音识别没授权，已按匀速滚动（去设置打开）"
                    case .notDetermined:
                        self.engine?.voiceStatus = "语音识别待授权"
                    @unknown default:
                        break
                    }
                }
            }
        }
        // Mic permission must be granted BEFORE activating a
        // playAndRecord/videoChat session, otherwise iOS does not
        // treat the app as being in a call and Camera kills the PiP.
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self else { return }
                if !granted {
                    self.lastError = "麦克风权限没给，切相机小窗会被收掉，去设置里打开"
                    self.engine?.status = self.lastError
                }
                self.beginFloating()
            }
        }
    }

    /// v14 fallback assertion for the switch-to-Camera transition:
    /// if the audio session is interrupted before PiP is established,
    /// iOS may suspend us in the gap. A background task only buys
    /// ~30s (renewed by the watchdog while floating is wanted); the
    /// real keep-alive remains mic capture + call-style PiP.
    private func renewBackgroundTask() {
        let remaining = UIApplication.shared.backgroundTimeRemaining
        guard backgroundTask == .invalid || remaining < 20 else { return }
        let old = backgroundTask
        backgroundTask = UIApplication.shared.beginBackgroundTask(
            withName: "teleprompter-floating") { [weak self] in
            guard let self, self.backgroundTask != .invalid else { return }
            UIApplication.shared.endBackgroundTask(self.backgroundTask)
            self.backgroundTask = .invalid
        }
        if old != .invalid { UIApplication.shared.endBackgroundTask(old) }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    /// Called from ContentView scenePhase changes.
    func sceneDidChange(background: Bool) {
        if background && floatingWanted { renewBackgroundTask() }
        updateDiagnostics()
    }

    private func beginFloating() {
        floatingWanted = true
        renewBackgroundTask()
        activateAudioSession()
        startMicCapture()
        startSilentAudio()
        if speechWanted { startSpeechRecognition() }
        startRendering()
        startDiagnosticsTimer()
        updateDiagnostics()
        guard let pipController else {
            // Simulator / unsupported: still render into the preview host
            // so the self-test screenshot shows the subtitle frames.
            engine?.status = "此环境不支持画中画，仅预览渲染"
            return
        }
        // Give the layer a few frames before asking iOS to float it.
        // v10: retry until PiP is actually possible/active instead of
        // one blind start call (a start while not possible fails
        // silently and the user sees "no window at all").
        pipRetryGeneration += 1
        startPiPWithRetry(attempt: 0, generation: pipRetryGeneration)
    }

    func stop() {
        pipRetryGeneration += 1
        stopKeepAlive()
        pipController?.stopPictureInPicture()
    }

    /// v19: when the user closes the PiP window (didStop) or stop()
    /// is called, actually release the mic/speech/session. Before,
    /// floatingWanted stayed true forever: the watchdog kept the
    /// microphone capturing and the session alive indefinitely after
    /// the window was gone — battery drain and a privacy problem
    /// (orange mic dot with no window). Rendering continues so the
    /// inline preview stays live.
    private func stopKeepAlive() {
        floatingWanted = false
        speechWanted = false
        stopSpeechRecognition()
        if audioEngine.isRunning { audioEngine.stop() }
        audioEngine.inputNode.removeTap(onBus: 0)
        micCaptureRunning = false
        silentPlayer?.stop()
        endBackgroundTask()
        try? AVAudioSession.sharedInstance().setActive(
            false, options: .notifyOthersOnDeactivation)
    }

    private func startPiPWithRetry(attempt: Int, generation: Int) {
        // v19: generation token — repeated start taps / failure
        // retries used to stack concurrent retry chains all calling
        // startPictureInPicture.
        guard generation == pipRetryGeneration, floatingWanted,
              let pipController, !pipController.isPictureInPictureActive else { return }
        // Video-call PiP requires the source view to be in a window,
        // visible and non-transparent at start time; starting while
        // detached fails silently. Wait for readiness like possible.
        let sourceReady = sourceView.map {
            $0.window != nil && !$0.isHidden && $0.alpha > 0.01
                && $0.bounds.width > 1 && $0.bounds.height > 1
        } ?? false
        if pipController.isPictureInPicturePossible && sourceReady {
            pipController.startPictureInPicture()
            engine?.status = "悬浮小窗开启中…"
            updateDiagnostics()
            return
        }
        if attempt < 20 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.startPiPWithRetry(attempt: attempt + 1, generation: generation)
            }
        } else {
            lastError = "小窗启动不了（possible/源视图未就绪），看诊断行"
            engine?.status = lastError
            updateDiagnostics()
        }
    }

    // MARK: - Keep-alive audio (silent, playback only, never records)

    private func activateAudioSession() {
        // Call-style PiP needs a call-style audio session:
        // .playAndRecord + .videoChat (with voip background mode in
        // Info.plist). The old .playback/.moviePlayback marks the app
        // as media playback, and iOS hides that PiP over Camera.
        let session = AVAudioSession.sharedInstance()
        do {
            // v10: mixWithOthers so Camera/Douyin taking the mic does
            // not hard-interrupt our session and suspend the app;
            // defaultToSpeaker keeps call routing. (allowBluetooth is
            // the deprecated HFP option; dropped.)
            try session.setCategory(.playAndRecord, mode: .videoChat,
                                    options: [.defaultToSpeaker, .mixWithOthers])
            // v13: align to Camera's 48kHz so switching apps does not
            // force a route/sample-rate reconfig that stops the engine.
            // Deliberately no setPreferredIOBufferDuration: a small
            // buffer fights Camera's and adds wakeups for no benefit.
            try? session.setPreferredSampleRate(48000)
            // v25 前置麦克风（自拍念稿方向）+ 单声道，识别更准。
            try? session.setPreferredInputNumberOfChannels(1)
            if let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic }),
               let front = mic.dataSources?.first(where: { $0.orientation == .front }) {
                try? mic.setPreferredDataSource(front)
                try? session.setPreferredInput(mic)
            }
            try session.setActive(true)
        } catch {
            lastError = "音频会话失败：\(error.localizedDescription)"
            engine?.status = lastError
            // v11: setActive commonly fails transiently right after an
            // interruption ends; retry once shortly after instead of
            // leaving the session dead (dead session = app suspends
            // in background = PiP gone).
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self else { return }
                do {
                    try AVAudioSession.sharedInstance().setActive(true)
                    self.startMicCapture()
                    self.startSilentAudio()
                } catch {
                    self.lastError = "音频会话重试仍失败：\(error.localizedDescription)"
                }
                self.updateDiagnostics()
            }
        }
    }

    /// Camera/Douyin taking the mic interrupts our session; when the
    /// interruption ends, reactivate and restart the silent keep-alive
    /// so background rendering (and the PiP window) survives.
    private func observeAudioInterruptions() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(), queue: .main) { [weak self] note in
            guard let self,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw)
            else { return }
            if type == .began {
                // v11: do NOT try to reclaim the session while the
                // interruption is active. setActive during another
                // app's recording either fails or fights Camera for
                // the mic, which can get our PiP stopped. Just count
                // it; recovery happens on .ended below.
                self.interruptionCount += 1
                self.interruptionActive = true
                self.micCaptureRunning = false
                self.updateDiagnostics()
                return
            }
            self.interruptionActive = false
            self.activateAudioSession()
            self.startMicCapture()
            self.startSilentAudio()
            // 相机抢麦期间识别任务已死，中断结束重建。
            if self.speechWanted { self.startSpeechRecognition() }
            self.updateDiagnostics()
        }
        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine, queue: .main) { [weak self] _ in
            // v13: old guard required micCaptureRunning, but an
            // interruption sets it false first, so the recovery path
            // could never run. Gate on intent + no active interruption.
            guard let self, self.floatingWanted, !self.interruptionActive else { return }
            self.startMicCapture()
        }
        for name in [AVAudioSession.routeChangeNotification,
                     AVAudioSession.mediaServicesWereResetNotification] {
            NotificationCenter.default.addObserver(
                forName: name, object: AVAudioSession.sharedInstance(),
                queue: .main) { [weak self] _ in
                guard let self, self.floatingWanted,
                      !self.interruptionActive else { return }
                self.activateAudioSession()
                self.startMicCapture()
                self.startSilentAudio()
                if self.speechWanted { self.startSpeechRecognition() }
            }
        }
    }

    /// Start (or restart) real input capture; buffers are discarded.
    private func startMicCapture() {
        // v11: stop before reconfiguring — removeTap/installTap on a
        // running engine can throw or silently keep the old format
        // after Camera changed the route/sample rate.
        if audioEngine.isRunning { audioEngine.stop() }
        let input = audioEngine.inputNode
        input.removeTap(onBus: 0)
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else {
            lastError = "麦克风输入不可用（权限或设备）"
            return
        }
        // v25 转 16kHz 单声道再喂识别：48k 立体声直喂是识别
        // 变差的常见原因，Speech 模型按 16k 单声道训练。
        if format.sampleRate != 16000 || format.channelCount != 1 {
            let out = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                    sampleRate: 16000, channels: 1, interleaved: false)
            converterOutFormat = out
            audioConverter = out.flatMap { AVAudioConverter(from: format, to: $0) }
        } else {
            audioConverter = nil; converterOutFormat = nil
        }
        // v27 转换器捕获为局部量：旧版 tap 在音频线程读 self.audioConverter，
        // 主线程 startMicCapture 同时写，竞态且转换器非线程安全。
        let tapConverter = audioConverter
        let tapOutFormat = converterOutFormat
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            guard let self, let request = self.currentRequest() else { return }
            guard let converter = tapConverter,
                  let outFormat = tapOutFormat else {
                request.append(buffer); return
            }
            let ratio = 16000 / buffer.format.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
            guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity)
            else { request.append(buffer); return }
            var fed = false
            var convError: NSError?
            converter.convert(to: out, error: &convError) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true; status.pointee = .haveData; return buffer
            }
            if convError == nil && out.frameLength > 0 {
                request.append(out)
            } else {
                request.append(buffer)
            }
        }
        audioEngine.prepare()
        do {
            try audioEngine.start()
            micCaptureRunning = true
            // v16: tap format can change when Camera grabs/releases
            // the mic (route/sample-rate). A recognition request fed
            // buffers in a new format silently stops producing
            // results, so rebuild it against the fresh tap.
            if speechWanted && floatingWanted && !interruptionActive {
                startSpeechRecognition()
            }
        } catch {
            micCaptureRunning = false
            lastError = "麦克风采集没启动：\(error.localizedDescription)"
            engine?.status = lastError
        }
    }

    /// One-line diagnostic shown under the preview at all times, so a
    /// failure is visible instead of guessed: PiP state, audio
    /// session, mic permission/capture, background modes, last error.
    func updateDiagnostics() {
        // v14: called from renderQueue (updateDebugIfNeeded) but reads
        // UIKit (applicationState, sourceView window/bounds/alpha).
        // UIKit off the main thread is undefined and can stall.
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.updateDiagnostics() }
            return
        }
        let session = AVAudioSession.sharedInstance()
        let modes = (Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes")
                     as? [String])?.joined(separator: "+") ?? "无"
        let perm: String
        switch session.recordPermission {
        case .granted: perm = "已授权"
        case .denied: perm = "被拒绝"
        case .undetermined: perm = "未询问"
        @unknown default: perm = "?"
        }
        let pipState = pipController == nil ? "未建"
            : (pipController!.isPictureInPictureActive ? "悬浮中" : "已建未浮")
        // v12 one-shot indicators: if the window dies over Camera,
        // these say why — app suspended (state/bgTime), mic engine
        // stopped, another app owns audio, source view detached from
        // its window, or the signing tool changed the bundle id
        // (which resets mic permission).
        let appState: String
        switch UIApplication.shared.applicationState {
        case .active: appState = "前台"
        case .inactive: appState = "过渡"
        case .background: appState = "后台"
        @unknown default: appState = "?"
        }
        let bgTime = UIApplication.shared.backgroundTimeRemaining
        let bgText = bgTime > 3600 ? "∞" : "\(Int(bgTime))s"
        let srcText: String
        if let sourceView {
            srcText = "窗:\(sourceView.window != nil ? "有" : "无")"
                + " 隐:\(sourceView.isHidden ? "是" : "否")"
                + " α:\(String(format: "%.1f", sourceView.alpha))"
                + " \(Int(sourceView.bounds.width))x\(Int(sourceView.bounds.height))"
        } else { srcText = "无源视图" }
        var text = "PiP:\(pipState) 可启:\(pipController?.isPictureInPicturePossible == true ? "是" : "否")"
            + " 状态:\(appState) 后台余:\(bgText)"
            + " 音频:\(session.category.rawValue)/\(session.mode.rawValue)"
            + " 他音:\(session.isOtherAudioPlaying ? "有" : "无")"
            + " 麦克风:\(perm)/\(audioEngine.isRunning ? "引擎跑" : "引擎停")"
            + " 保活:\(silentPlayer?.isPlaying == true ? "播" : "停")"
            + " 打断:\(interruptionCount)\(interruptionActive ? "(中)" : "")"
            + " 采样:\(Int(session.sampleRate))"
            + " 低电:\(ProcessInfo.processInfo.isLowPowerModeEnabled ? "是" : "否")"
            + " 热:\(ProcessInfo.processInfo.thermalState.rawValue)"
            + " 源:\(srcText)"
            + " 跟读:\(engine?.followMode.rawValue ?? "?")/\(recognitionTask != nil ? "识别中" : "未识别")"
            + " 底:\(engine?.background.rawValue ?? "?") 窗:\(currentWindowSize.rawValue)"
            + " 后台:\(modes) 帧:\(framesEnqueued) 池失败:\(poolFailures)"
            + " 包:\(Bundle.main.bundleIdentifier ?? "?")"
        if !lastError.isEmpty { text += " ⚠️\(lastError)" }
        DispatchQueue.main.async { [weak self] in
            self?.engine?.diagnostics = text
        }
    }

    /// Diagnostics must refresh on their own: after returning from
    /// Camera the old event-driven line was stale and proved nothing.
    private func startDiagnosticsTimer() {
        guard diagnosticsTimer == nil else { return }
        // v14: .common mode — a default-mode timer stalls during
        // scroll tracking / modal presentation, exactly when the
        // watchdog is needed.
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            // v13 watchdog: if the system stopped the engine/player in
            // background (no notification, or one we missed) and no
            // interruption is active, restart keep-alive within 1s
            // instead of staying dead until the user returns.
            if self.floatingWanted && !self.interruptionActive {
                if !self.audioEngine.isRunning { self.startMicCapture() }
                if self.silentPlayer?.isPlaying != true { self.startSilentAudio() }
                if self.speechWanted && self.recognitionTask == nil
                    && self.audioEngine.isRunning
                    && Date() >= self.speechNextRetry {
                    self.startSpeechRecognition()
                }
            }
            self.renewBackgroundTask()
            self.updateDiagnostics()
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        diagnosticsTimer = timer
    }

    // MARK: - 语音跟读（SFSpeechRecognizer 中文）

    /// 界面切换跟读方式时调用。
    func setFollowMode(_ mode: FollowMode) {
        if suppressModeChange { suppressModeChange = false; return }
        engine?.followMode = mode
        speechWanted = mode == .voice
        // v27 匀速滚过一段再切跟读：跟读位置还停在旧处，标记/目标全错位。
        if speechWanted { engine?.syncVoiceToOffset() }
        if speechWanted {
            SFSpeechRecognizer.requestAuthorization { [weak self] status in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if status == .authorized {
                        self.engine?.voiceStatus = "语音跟读已授权，念到哪滚到哪"
                        if self.floatingWanted { self.startSpeechRecognition() }
                    } else if status == .denied || status == .restricted {
                        self.speechWanted = false
                        self.suppressModeChange = true
                        self.engine?.followMode = .steady
                        self.engine?.voiceStatus = "语音识别没授权，已按匀速滚动（去设置打开）"
                    }
                }
            }
        } else {
            stopSpeechRecognition()
            engine?.voiceStatus = "匀速滚动"
        }
    }

    private func startSpeechRecognition() {
        guard speechWanted, floatingWanted, !interruptionActive else { return }
        // No mic permission = no buffers = instant error loop.
        guard AVAudioSession.sharedInstance().recordPermission == .granted else {
            engine?.voiceStatus = "麦克风没授权，跟读用不了（去设置打开）"
            return
        }
        guard let speechRecognizer, speechRecognizer.isAvailable else {
            engine?.voiceStatus = "语音识别暂不可用，已按匀速滚动"
            speechNextRetry = Date().addingTimeInterval(5)
            return
        }
        stopSpeechRecognition()
        speechGeneration += 1
        let generation = speechGeneration
        let request = SFSpeechAudioBufferRecognitionRequest()
        // v23 部分结果即时推进：partial 一到就匹配推进，
        // 不等整句 final；dictation 模式按连续念稿优化，
        // 关标点省掉等标点判定的延迟（匹配本来就去标点）。
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        if #available(iOS 16.0, *) {
            request.addsPunctuation = false
        }
        // v25 云端优先：中文云端模型明显比本地准，旧版强制本地
        // 是识别度差的主因。云端报错（无网等）才降本地。
        request.requiresOnDeviceRecognition =
            speechUseOnDevice && speechRecognizer.supportsOnDeviceRecognition
        if let engine {
            request.contextualStrings = engine.contextualPhrases()
        }
        setRequest(request)
        recognitionTask = speechRecognizer.recognitionTask(with: request) { [weak self] result, error in
            // v19: this handler runs on an unspecified queue; all
            // speech state (generation/backoff/task) is main-thread
            // owned. Hop first, then touch anything.
            let candidates = result?.transcriptions.prefix(5)
                .map(\.formattedString) ?? []
            let text = candidates.first
            let isFinal = result?.isFinal ?? false
            let hadError = error != nil
            let wasOnDevice = request.requiresOnDeviceRecognition
            DispatchQueue.main.async {
                guard let self, generation == self.speechGeneration else { return }
                if let text {
                    self.speechBackoff = 0.4
                    self.speechCloudErrorStreak = 0
                    if let engine = self.engine {
                        // v25 备选转写逐个试匹配，最优不一定对得上文案。
                        // v27 备选是同一句话的不同转写，只能用一个：
                        // 旧版逐个全试、每个都推进，位置被重复推进超前。
                        var advanced = false
                        for cand in candidates {
                            if engine.matchRecognized(cand) { advanced = true; break }
                        }
                        if advanced {
                            engine.voiceStatus = "跟读中：…\(String(text.suffix(12)))"
                        }
                    }
                    if isFinal {
                        self.restartSpeechSoon()
                        return
                    }
                }
                if hadError {
                    if !wasOnDevice {
                        self.speechCloudErrorStreak += 1
                        if self.speechCloudErrorStreak >= 2 { self.speechUseOnDevice = true }
                    } else {
                        self.speechUseOnDevice = false; self.speechCloudErrorStreak = 0
                    }
                    self.restartSpeechSoon()
                }
            }
        }
        engine?.voiceStatus = request.requiresOnDeviceRecognition ? "语音跟读中（本地），照着念" : "语音跟读中（云端），照着念"
    }

    private func restartSpeechSoon() {
        stopSpeechRecognition()
        guard speechWanted, floatingWanted, !interruptionActive else { return }
        speechRestartCount += 1
        // Exponential backoff capped at 8s: Camera holding the mic or
        // a missing model must not spin up tasks several times a
        // second and fight Camera for the input.
        let delay = speechBackoff
        speechBackoff = min(speechBackoff * 2, 8)
        speechNextRetry = Date().addingTimeInterval(delay)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.speechWanted, self.floatingWanted,
                  !self.interruptionActive else { return }
            if !self.audioEngine.isRunning { self.startMicCapture() }
            self.startSpeechRecognition()
        }
    }

    private func stopSpeechRecognition() {
        speechGeneration += 1
        recognitionTask?.cancel()
        recognitionTask = nil
        currentRequest()?.endAudio()
        setRequest(nil)
    }

    private func startSilentAudio() {
        guard silentPlayer == nil else { silentPlayer?.play(); return }
        // 1 second of silent 16-bit PCM wav, looped at near-zero volume.
        var data = Data()
        // v13: 48kHz to match Camera/session; an 8kHz file can pull
        // the session sample rate down and fight Camera's 48kHz.
        let sampleRate = 48000
        let byteCount = sampleRate * 2
        func appendLE32(_ v: UInt32) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 4)) }
        func appendLE16(_ v: UInt16) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 2)) }
        data.append(Data("RIFF".utf8)); appendLE32(UInt32(36 + byteCount))
        data.append(Data("WAVEfmt ".utf8)); appendLE32(16); appendLE16(1); appendLE16(1)
        appendLE32(UInt32(sampleRate)); appendLE32(UInt32(sampleRate * 2)); appendLE16(2); appendLE16(16)
        data.append(Data("data".utf8)); appendLE32(UInt32(byteCount))
        data.append(Data(count: byteCount))
        silentPlayer = try? AVAudioPlayer(data: data)
        silentPlayer?.numberOfLoops = -1
        silentPlayer?.volume = 0.01
        silentPlayer?.prepareToPlay()
        if silentPlayer?.play() != true {
            engine?.status = "保活音频没启动，小窗可能被系统收掉"
        }
    }

    // MARK: - Pixel buffer pool (IOSurface-backed)

    private func makePixelBufferPool() {
        let w = width, h = height
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            // The key v1/v2 missed: without an IOSurface the system PiP
            // compositor cannot read the frame and shows black.
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        // v14: preallocate a few buffers; allocation is capped at
        // enqueue time (see renderAndEnqueueFrame) so a backed-up
        // renderer queue cannot force unbounded IOSurface allocation.
        let poolAttrs: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: 6
        ]
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                             poolAttrs as CFDictionary,
                                             attrs as CFDictionary, &pool)
        if status == kCVReturnSuccess {
            // Size may have switched mid-creation; never install a
            // pool whose dimensions no longer match the frame.
            dimsLock.lock()
            if _width == w && _height == h { pixelBufferPool = pool }
            dimsLock.unlock()
        }
    }

    // MARK: - Rendering

    private func startRendering() {
        renderQueue.async { [weak self] in
            guard let self, !self.rendering else { return }
            self.rendering = true
            self.frameIndex = 0
            self.lastTick = Date()
            // Reset whichever single timing owner setupIfNeeded chose.
            if #available(iOS 18.0, *) {
                self.renderSynchronizer?.setRate(1, time: .zero)
            } else if let timebase = self.legacyTimebase {
                CMTimebaseSetTime(timebase, time: .zero)
                CMTimebaseSetRate(timebase, rate: 1)
            }
            self.flushRemovingImage()
            self.requestFramesWhenReady()
            // v10: independent 30fps pump timer. Relying only on
            // requestMediaDataWhenReady means frames stop if the
            // system stops calling back while the window floats over
            // another app; the timer keeps offering frames whenever
            // the layer is ready (pumpFrames itself paces to 30fps).
            let timer = DispatchSource.makeTimerSource(queue: self.renderQueue)
            timer.schedule(deadline: .now() + 0.1, repeating: 1.0 / 30.0, leeway: .milliseconds(3))
            timer.setEventHandler { [weak self] in self?.pumpFrames() }
            timer.resume()
            self.pumpTimer = timer
        }
    }

    /// Called on renderQueue whenever the layer wants more media data.
    /// Enqueues frames at a steady 30fps cadence, only while the layer
    /// reports it is ready for more.
    /// v11: PTS is a frame counter, but the synchronizer/timebase runs
    /// in real time. If the pump stalls (background throttling, Camera
    /// grabbing resources), PTS falls seconds behind the clock and the
    /// renderer drops/stalls frames — window freezes then vanishes.
    /// Re-anchor the clock to the next PTS whenever drift exceeds 0.5s.
    private func resyncClockIfDrifted() {
        let pts = Double(frameIndex) / Double(fps)
        if #available(iOS 18.0, *) {
            guard let sync = renderSynchronizer else { return }
            let now = sync.currentTime().seconds
            if now.isFinite, abs(now - pts) > 0.5 {
                sync.setRate(1, time: CMTime(value: frameIndex, timescale: fps))
            }
        } else if let timebase = legacyTimebase {
            let now = CMTimebaseGetTime(timebase).seconds
            if now.isFinite, abs(now - pts) > 0.5 {
                CMTimebaseSetTime(timebase, time: CMTime(value: frameIndex, timescale: fps))
                CMTimebaseSetRate(timebase, rate: 1)
            }
        }
    }

    private func schedulePump(after delay: TimeInterval) {
        // renderQueue only. One pending wake-up at a time, ever.
        guard !pumpScheduled else { return }
        pumpScheduled = true
        renderQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.pumpScheduled = false
            self.pumpFrames()
        }
    }

    private func pumpFrames() {
        resyncClockIfDrifted()
        while readyForMoreMediaData {
            // Pace to 30fps: if the next frame is not due yet, wait for
            // the layer to ask again instead of flooding it.
            let now = Date()
            if let last = lastTick, now.timeIntervalSince(last) < 1.0 / Double(fps) {
                schedulePump(after: 1.0 / Double(fps) - now.timeIntervalSince(last))
                return
            }
            let dt = min(now.timeIntervalSince(lastTick ?? now), 0.1)
            lastTick = now
            // v14: offset is not @Published; advancing it here avoids
            // flooding the main queue 30x/s (a blocked main thread
            // used to stall scrolling while frames kept rendering).
            engine?.advance(dt: dt)
            if renderAndEnqueueFrame() {
                framesEnqueued += 1
            } else {
                framesDropped += 1
                // Avoid a tight retry loop on persistent failure.
                schedulePump(after: 0.1)
                updateDebugIfNeeded()
                return
            }
            updateDebugIfNeeded()
        }
    }

    private func updateDebugIfNeeded() {
        let now = Date()
        guard now.timeIntervalSince(lastDebugUpdate) >= 1 else { return }
        lastDebugUpdate = now
        let text = "帧 \(framesEnqueued) 丢 \(framesDropped) layer:\(renderingStatusText)"
        updateDiagnostics()
        DispatchQueue.main.async { [weak self] in
            self?.engine?.debugInfo = text
        }
    }

    /// Draws one frame into a pooled IOSurface buffer and enqueues it.
    /// Returns false if any step failed (counted as a dropped frame).
    private func renderAndEnqueueFrame() -> Bool {
        guard let engine else { return false }
        // v22: snapshot pool + dims atomically. Reading them in
        // separate lock sections let a size switch land in between:
        // pool buffers at the old size, width/height at the new —
        // CGContext then writes past the buffer (crash/corruption).
        dimsLock.lock(); let pool0 = pixelBufferPool; dimsLock.unlock()
        if pool0 == nil { makePixelBufferPool() }
        dimsLock.lock()
        let pool = pixelBufferPool; let width = _width; let height = _height
        dimsLock.unlock()
        guard let pool else { return false }

        var pixelBuffer: CVPixelBuffer?
        // Cap in-flight buffers: frames retained by two renderer
        // queues + the compositor otherwise exhaust the pool into
        // fresh IOSurface allocations (slow, memory growth). Over the
        // cap we drop this frame instead of allocating.
        let aux: [String: Any] = [kCVPixelBufferPoolAllocationThresholdKey as String: 10]
        let poolStatus = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
            kCFAllocatorDefault, pool, aux as CFDictionary, &pixelBuffer)
        guard poolStatus == kCVReturnSuccess, let buffer = pixelBuffer,
              CVPixelBufferGetWidth(buffer) == width,
              CVPixelBufferGetHeight(buffer) == height else {
            poolFailures += 1
            return false
        }

        CVPixelBufferLockBaseAddress(buffer, [])
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(data: base, width: width, height: height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: Self.colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                        | CGBitmapInfo.byteOrder32Little.rawValue)
        else {
            CVPixelBufferUnlockBaseAddress(buffer, [])
            return false
        }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        drawScript(engine: engine, in: context, width: width, height: height)
        UIGraphicsPopContext()
        context.flush()
        // Unlock BEFORE enqueue so the display layer / compositor can
        // read the surface immediately.
        CVPixelBufferUnlockBaseAddress(buffer, [])

        // v22: a cached format from before a size switch describes
        // the old dimensions; pairing it with a new-size buffer
        // fails the renderer. Validate dims, and only cache a
        // freshly made format if the size is still current.
        dimsLock.lock(); var format = formatDescription; dimsLock.unlock()
        if let f = format {
            let d = CMVideoFormatDescriptionGetDimensions(f)
            if Int(d.width) != width || Int(d.height) != height { format = nil }
        }
        if format == nil {
            var made: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                         imageBuffer: buffer,
                                                         formatDescriptionOut: &made)
            dimsLock.lock()
            if _width == width && _height == height { formatDescription = made }
            dimsLock.unlock()
            format = made
        }
        guard let format else { return false }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: fps),
            presentationTimeStamp: CMTime(value: frameIndex, timescale: fps),
            decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: buffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sample)
        guard sampleStatus == noErr, let sample else { return false }
        // No DisplayImmediately attachment: Apple says not to combine it
        // with a synchronizer/controlTimebase. Frame-counter PTS against
        // the single timing owner (reset to zero in startRendering)
        // schedules each frame.
        if renderingFailed {
            flushRemovingImage()
        }
        enqueueFrame(sample)
        frameIndex += 1
        return true
    }

    private func drawScript(engine: PrompterEngine, in context: CGContext,
                            width: Int, height: Int) {
        // v19: read UI-owned fields via the lock-protected snapshot;
        // direct reads raced main-thread writes (String COW race).
        // v22: width/height come from the caller so layout always
        // matches the actual buffer, even mid size-switch.
        let snap = engine.renderSnapshot()
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        let main: UIColor
        let dim: UIColor
        // 32BGRA premultipliedFirst carries alpha: clearing instead of
        // filling gives a truly transparent frame. If the PiP window
        // composites over black, white/orange text stays readable.
        context.clear(rect)
        switch snap.background {
        case .transparent:
            // v21: system PiP window fills frame alpha with its own
            // dark backdrop (device-proven), so a fully clear frame
            // just looks dark grey. Semi-transparent black fill +
            // callVC.view.alpha (applyBackground) is the closest
            // public-API approximation: if the system composites
            // the content view over the camera, the window goes
            // translucent; if it does not, this reads as a soft
            // dark backing that keeps white/orange text readable.
            UIColor.black.withAlphaComponent(0.35).setFill(); context.fill(rect)
            main = .white; dim = UIColor(white: 0.85, alpha: 1)
        case .black:
            UIColor.black.setFill(); context.fill(rect)
            main = .white; dim = UIColor(white: 0.7, alpha: 1)
        case .white:
            UIColor.white.setFill(); context.fill(rect)
            main = .black; dim = UIColor(white: 0.45, alpha: 1)
        }

        if engine.countdown > 0 {
            let text = "\(engine.countdown)" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.boldSystemFont(ofSize: min(160, CGFloat(height) * 0.6)),
                .foregroundColor: UIColor.systemOrange
            ]
            let size = text.size(withAttributes: attrs)
            text.draw(at: CGPoint(x: (CGFloat(width) - size.width) / 2,
                                  y: (CGFloat(height) - size.height) / 2),
                      withAttributes: attrs)
            return
        }

        let fontSize = CGFloat(snap.fontSize)
        let lineHeight = fontSize * 1.35
        // v14: cache line layout; re-splitting the whole script every
        // frame was pure waste on the render thread.
        // v19: key by hash+count, not the whole script — interpolating
        // a 20000-char script into a key string copied it 30x/s.
        let layoutKey = "\(snap.script.hashValue)|\(snap.script.count)|\(snap.fontSize)|\(width)"
        if layoutKey != cachedLayoutKey {
            cachedLayoutKey = layoutKey
            let charsPerLine = max(6, Int(Double(width - 100) / (fontSize * 0.95)))
            var built: [String] = []
            var builtIndices: [[Int]] = []
            var normIndex = 0
            let punct = "，。！？!?；;：:、…—·「」『』（）()《》〈〉“”‘’.,\u{22}\u{27}"
            let separators = CharacterSet(charactersIn: "。！？!?；;\n")
            let sentences = snap.script.components(separatedBy: separators)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            for sentence in sentences {
                var rest = sentence
                while !rest.isEmpty {
                    let chunk = String(rest.prefix(charsPerLine))
                    built.append(chunk)
                    builtIndices.append(chunk.map { ch in
                        if ch.isWhitespace || punct.contains(ch) { return -1 }
                        defer { normIndex += 1 }
                        return normIndex
                    })
                    rest = String(rest.dropFirst(charsPerLine))
                }
                built.append("") // gap between sentences
                builtIndices.append([])
            }
            cachedLines = built.isEmpty ? ["点编辑文案", "粘贴你的文案"] : built
            cachedLineIndices = built.isEmpty ? [[], []] : builtIndices
            cachedTotalHeight = Double(cachedLines.count) * Double(lineHeight)
        }
        let lines = cachedLines
        let totalHeight = cachedTotalHeight
        // Loop back to top: voice position must reset too or
        // matching stays pinned at the end and never advances.
        engine.resetLoopIfNeeded(totalHeight: totalHeight,
                                 viewportHeight: Double(height))
        let offset = engine.currentOffset()

        // v14: cache the three attribute sets (current/dim/main);
        // building UIFont + NSShadow (blur) per line per frame was
        // the main draw cost.
        let attrsKey = "\(snap.fontSize)|\(snap.background.rawValue)"
        if attrsKey != cachedAttrsKey {
            cachedAttrsKey = attrsKey
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            func makeAttrs(_ color: UIColor) -> [NSAttributedString.Key: Any] {
                let shadow = NSShadow()
                // 透明底压在相机画面上：重阴影 + 描边保证任何底色可读。
                shadow.shadowColor = snap.background == .white
                    ? UIColor(white: 0, alpha: 0.18) : UIColor(white: 0, alpha: 0.75)
                shadow.shadowOffset = CGSize(width: 0, height: 1)
                shadow.shadowBlurRadius = 2
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: fontSize, weight: .heavy),
                    .foregroundColor: color,
                    .paragraphStyle: paragraph,
                    .shadow: shadow]
                return attrs
            }
            var currentChar = makeAttrs(.white)
            currentChar[.backgroundColor] = UIColor.systemOrange
            cachedAttrs = ["current": makeAttrs(.systemOrange),
                           "dim": makeAttrs(dim),
                           "main": makeAttrs(main),
                           "read": makeAttrs(.systemOrange),
                           "currentChar": currentChar]
        }
        let centerY = CGFloat(height) / 2
        // v19: only iterate the visible window — enumerating every
        // line of a 20000-char script (thousands) 30x/s just to skip
        // off-screen ones is wasted render-thread work.
        let firstVisible = max(0, Int((offset - Double(height)) / Double(lineHeight)))
        let lastVisible = min(lines.count,
                              Int((offset + Double(height)) / Double(lineHeight)) + 2)
        guard firstVisible < lastVisible else { return }
        // v25 逐字标记：念过的字橙色、当前字橙底白字、没念的
        // 原色。不再整行变色。匀速模式保持整行标记。
        let matched = snap.followMode == .voice ? engine.voiceProgress() : -1
        for index in firstVisible..<lastVisible where !lines[index].isEmpty {
            let line = lines[index]
            let y = centerY + CGFloat(index) * lineHeight - CGFloat(offset) - lineHeight / 2
            guard y > -lineHeight, y < CGFloat(height) + lineHeight else { continue }
            let isCurrent = abs(y + lineHeight / 2 - centerY) < lineHeight / 2
            let baseKey = matched >= 0 ? (y < centerY ? "dim" : "main")
                : (isCurrent ? "current" : (y < centerY ? "dim" : "main"))
            guard let baseAttrs = cachedAttrs[baseKey] else { continue }
            let rect = CGRect(x: 24, y: y, width: CGFloat(width) - 48, height: lineHeight)
            if matched < 0 || index >= cachedLineIndices.count {
                (line as NSString).draw(in: rect, withAttributes: baseAttrs)
                continue
            }
            let attributed = NSMutableAttributedString(string: line, attributes: baseAttrs)
            let indices = cachedLineIndices[index]
            var utf16Pos = 0
            for (pos, ch) in line.enumerated() {
                let len = String(ch).utf16.count
                if pos < indices.count {
                    let norm = indices[pos]
                    if norm >= 0 && norm < matched, let a = cachedAttrs["read"] {
                        attributed.setAttributes(a, range: NSRange(location: utf16Pos, length: len))
                    } else if norm == matched, let a = cachedAttrs["currentChar"] {
                        attributed.setAttributes(a, range: NSRange(location: utf16Pos, length: len))
                    }
                }
                utf16Pos += len
            }
            attributed.draw(in: rect)
        }

    }
}

extension PiPController: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        if let callVC = callViewController {
            clearSystemBackdrop(in: callVC.view)
            callVC.view.alpha = currentBackground == .transparent ? 0.6 : 1.0
        }
        engine?.status = "小窗开启中…"
        updateDiagnostics()
    }
    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        engine?.pipActive = true
        engine?.status = "小窗已悬浮，切相机/抖音照着念"
        updateDiagnostics()
    }
    func pictureInPictureControllerWillStopPictureInPicture(_ controller: AVPictureInPictureController) {
        updateDiagnostics()
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        engine?.pipActive = false
        engine?.status = "小窗已关闭"
        // v11: reset start-retry budget so the next start() can retry;
        // rendering keeps running for the inline preview.
        startFailureCount = 0
        // v19: window gone = release mic/speech/session (see
        // stopKeepAlive). Next start() re-acquires everything.
        pipRetryGeneration += 1
        stopKeepAlive()
        updateDiagnostics()
    }
    /// v11: samples (DeltaChat, ARTC) all implement restore; without
    /// it, tapping the PiP window to return can leave the controller
    /// in a stopped state that never restarts cleanly.
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
    }
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        lastError = "小窗启动失败：\(error.localizedDescription)"
        engine?.status = lastError
        updateDiagnostics()
        // v11: a failed start was previously terminal. Retry a few
        // times (source view may not have been in a window yet).
        startFailureCount += 1
        if startFailureCount <= 5 && floatingWanted {
            pipRetryGeneration += 1
            let generation = pipRetryGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.startPiPWithRetry(attempt: 0, generation: generation)
            }
        }
    }
}

extension PiPController: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureControllerTimeRangeForPlayback(
        _ controller: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }
    func pictureInPictureControllerIsPlaybackPaused(
        _ controller: AVPictureInPictureController) -> Bool {
        // Never report paused: during the countdown / pause we still render
        // frames, and a paused report makes iOS freeze the PiP window.
        false
    }
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        engine?.isPlaying = playing
        engine?.status = playing ? "滚动中" : "已暂停"
    }
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    skipByInterval skipInterval: CMTime,
                                    completion completionHandler: @escaping () -> Void) {
        engine?.skipSentences(skipInterval.seconds >= 0 ? 1 : -1)
        completionHandler()
    }
}

