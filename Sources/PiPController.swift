import AVFoundation
import AVKit
import UIKit

/// Call-style Picture in Picture: renders the scrolling script into an
/// AVSampleBufferDisplayLayer. Unlike a web video PiP, this keeps showing
/// over the system Camera / Douyin because iOS treats it like a video call.
final class PiPController: NSObject {
    let displayLayer = AVSampleBufferDisplayLayer()
    private var pipController: AVPictureInPictureController?
    private var renderTimer: Timer?
    private var lastTick: Date?
    private var silentPlayer: AVAudioPlayer?
    weak var engine: PrompterEngine?

    private let width = 720
    private let height = 480

    override init() {
        super.init()
        displayLayer.videoGravity = .resizeAspectFill
        var timebase: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault,
                                        sourceClock: CMClockGetHostTimeClock(),
                                        timebaseOut: &timebase)
        if let timebase {
            // Align the timebase with the host clock BEFORE setting the rate.
            // A fresh timebase starts at time zero while host-clock PTS values
            // are seconds-since-boot, so frames were scheduled far in the
            // future and the PiP window stayed black.
            CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(timebase, rate: 1)
            displayLayer.controlTimebase = timebase
        }
        if AVPictureInPictureController.isPictureInPictureSupported() {
            let source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: displayLayer, playbackDelegate: self)
            pipController = AVPictureInPictureController(contentSource: source)
            pipController?.delegate = self
            pipController?.requiresLinearPlayback = false
        }
    }

    var isSupported: Bool { pipController != nil }
    var isActive: Bool { pipController?.isPictureInPictureActive ?? false }

    func start() {
        guard let pipController else {
            engine?.status = "这台设备不支持画中画"
            return
        }
        activateAudioSession()
        startSilentAudio()
        if let timebase = displayLayer.controlTimebase {
            CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(timebase, rate: 1)
        }
        displayLayer.flushAndRemoveImage()
        startRendering()
        // Give the layer a few frames before asking iOS to float it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, !pipController.isPictureInPictureActive else { return }
            pipController.startPictureInPicture()
            self.engine?.status = "悬浮小窗开启中…"
        }
    }

    func stop() {
        pipController?.stopPictureInPicture()
    }

    // MARK: - Keep-alive audio (silent, playback only, never records)

    private func activateAudioSession() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    private func startSilentAudio() {
        guard silentPlayer == nil else { silentPlayer?.play(); return }
        // 1 second of silent 16-bit PCM wav, looped at near-zero volume.
        var data = Data()
        let sampleRate = 8000
        let byteCount = sampleRate * 2
        func appendLE32(_ v: UInt32) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 4)) }
        func appendLE16(_ v: UInt16) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 2)) }
        data.append("RIFF".data(using: .ascii)!); appendLE32(UInt32(36 + byteCount))
        data.append("WAVEfmt ".data(using: .ascii)!); appendLE32(16); appendLE16(1); appendLE16(1)
        appendLE32(UInt32(sampleRate)); appendLE32(UInt32(sampleRate * 2)); appendLE16(2); appendLE16(16)
        data.append("data".data(using: .ascii)!); appendLE32(UInt32(byteCount))
        data.append(Data(count: byteCount))
        silentPlayer = try? AVAudioPlayer(data: data)
        silentPlayer?.numberOfLoops = -1
        silentPlayer?.volume = 0.01
        silentPlayer?.play()
    }

    // MARK: - Rendering

    private func startRendering() {
        guard renderTimer == nil else { return }
        lastTick = Date()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.renderFrame()
        }
        RunLoop.main.add(timer, forMode: .common)
        renderTimer = timer
    }

    private func renderFrame() {
        guard let engine else { return }
        let now = Date()
        let dt = min(now.timeIntervalSince(lastTick ?? now), 0.1)
        lastTick = now
        engine.advance(dt: dt)

        var pixelBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferCGImageCompatibilityKey as String: true,
                                    kCVPixelBufferCGBitmapContextCompatibilityKey as String: true]
        CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                            kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pixelBuffer)
        guard let buffer = pixelBuffer else { return }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(data: base, width: width, height: height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                        | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }

        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        drawScript(engine: engine, in: context)
        UIGraphicsPopContext()

        enqueue(buffer)
    }

    private func drawScript(engine: PrompterEngine, in context: CGContext) {
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        let bg: UIColor
        let main: UIColor
        let dim: UIColor
        switch engine.background {
        case .black: bg = .black; main = .white; dim = UIColor(white: 0.55, alpha: 1)
        case .gray: bg = UIColor(white: 0.25, alpha: 1); main = .white; dim = UIColor(white: 0.7, alpha: 1)
        case .white: bg = .white; main = .black; dim = UIColor(white: 0.45, alpha: 1)
        }
        bg.setFill()
        context.fill(rect)

        if engine.countdown > 0 {
            let text = "\(engine.countdown)" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.boldSystemFont(ofSize: 160),
                .foregroundColor: UIColor.systemOrange
            ]
            let size = text.size(withAttributes: attrs)
            text.draw(at: CGPoint(x: (CGFloat(width) - size.width) / 2,
                                  y: (CGFloat(height) - size.height) / 2),
                      withAttributes: attrs)
            return
        }

        let fontSize = CGFloat(engine.fontSize)
        let lineHeight = fontSize * 1.35
        let charsPerLine = max(6, Int(660 / (fontSize * 0.95)))
        var lines: [String] = []
        for sentence in engine.sentences {
            var rest = sentence
            while !rest.isEmpty {
                lines.append(String(rest.prefix(charsPerLine)))
                rest = String(rest.dropFirst(charsPerLine))
            }
            lines.append("") // gap between sentences
        }
        if lines.isEmpty { lines = ["（先编辑文案）"] }

        // Loop back to the top after the last line passes the centre.
        let totalHeight = Double(lines.count) * Double(lineHeight)
        if engine.offset > totalHeight + Double(height) / 2 { engine.offset = 0 }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let centerY = CGFloat(height) / 2
        for (index, line) in lines.enumerated() where !line.isEmpty {
            let y = centerY + CGFloat(index) * lineHeight - CGFloat(engine.offset) - lineHeight / 2
            guard y > -lineHeight, y < CGFloat(height) + lineHeight else { continue }
            let isCurrent = abs(y + lineHeight / 2 - centerY) < lineHeight / 2
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.boldSystemFont(ofSize: fontSize),
                .foregroundColor: isCurrent ? UIColor.systemOrange : (y < centerY ? dim : main),
                .paragraphStyle: paragraph
            ]
            (line as NSString).draw(in: CGRect(x: 24, y: y, width: CGFloat(width) - 48, height: lineHeight),
                                    withAttributes: attrs)
        }
    }

    private func enqueue(_ buffer: CVPixelBuffer) {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                     imageBuffer: buffer,
                                                     formatDescriptionOut: &format)
        guard let format else { return }
        // PTS must be in the controlTimebase's time, not raw host time.
        let pts: CMTime
        if let timebase = displayLayer.controlTimebase {
            pts = CMTimebaseGetTime(timebase)
        } else {
            pts = CMClockGetTime(CMClockGetHostTimeClock())
        }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                                                 imageBuffer: buffer,
                                                 formatDescription: format,
                                                 sampleTiming: &timing,
                                                 sampleBufferOut: &sample)
        guard let sample else { return }
        // Show this frame immediately instead of waiting for its PTS.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if displayLayer.status == .failed { displayLayer.flushAndRemoveImage() }
        displayLayer.enqueue(sample)
    }
}

extension PiPController: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        engine?.pipActive = true
        engine?.status = "小窗已悬浮，切相机/抖音照着念"
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        engine?.pipActive = false
        engine?.status = "小窗已关闭"
    }
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        engine?.status = "小窗没打开，再点一次开始悬浮"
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
