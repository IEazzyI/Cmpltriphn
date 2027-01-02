import SwiftUI
import AVKit
import AVFoundation
import Combine

@MainActor
private struct ForgeFrame {
    let heading: String
    let detail: String
    let heat: Int
    let fraction: Double

    init(_ chain: ChainRunner) {
        heat = BuildHeat.state
        fraction = chain.forgeDisplayFraction
        if let c = BuildClock.shaderCounter(chain.stageText) {
            heading = "Шейдеры  \(c.done) / \(c.total)"
            if let pace = chain.shaderPace.estimate(done: c.done, total: c.total),
               pace.remaining.isFinite, pace.remaining >= 0, pace.remaining < 1e9 {
                let seconds = Int(ceil(pace.remaining))
                let eta = seconds < 60 ? "\(seconds) с" : "\((seconds+59)/60) мин"
                detail = String(format: "%.1f ш/с", pace.ratePerSec) + "  ·  примерно " + eta
            } else {
                detail = c.done >= c.total ? "Обработка завершена" : "Замер скорости…"
            }
        } else {
            heading = chain.stageCount > 0 ? "Этап \(chain.stageIndex) из \(chain.stageCount)" : "Подготовка"
            detail = String(ForgeRussian.display(chain.stageText).prefix(70))
        }
    }
}

extension ChainRunner {
    @MainActor var forgeDisplayFraction: Double {
        if let c = BuildClock.shaderCounter(stageText), c.total > 0 {
            return ForgeRules.fraction(Double(c.done) / Double(c.total))
        }
        return ForgeRules.fraction(stageFraction)
    }
}

struct ForgePiPControls: View {
    @ObservedObject var chain: ChainRunner
    var compact = false
    @ObservedObject private var monitor = ForgePiP.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !compact && BuildClock.shaderCounter(chain.stageText) != nil {
                Text(ForgeFrame(chain).detail).font(.subheadline.monospacedDigit())
                if BuildHeat.state >= 2 {
                    Text("Сильный нагрев может снизить скорость сборки.").font(.caption).foregroundStyle(.orange)
                }
            }
            if AVPictureInPictureController.isPictureInPictureSupported() {
                HStack {
                    if monitor.open {
                        ForgePreview(monitor: monitor).frame(width: 96, height: 54)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    Button {
                        if monitor.open { monitor.close() } else { monitor.begin(chain) }
                    } label: {
                        Label(monitor.open ? "Закрыть окно" : "Картинка в картинке",
                              systemImage: monitor.open ? "pip.exit" : "pip.enter")
                    }.buttonStyle(.bordered)
                }
                if let error = monitor.error { Text(error).font(.caption).foregroundStyle(.orange) }
            }
        }
    }
}

private struct ForgePreview: UIViewRepresentable {
    let monitor: ForgePiP
    final class Surface: UIView {
        override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    }
    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        monitor.attach(view.layer as! AVSampleBufferDisplayLayer)
        return view
    }
    func updateUIView(_ uiView: Surface, context: Context) {}
}

// PiP displays the runner's progress. BackgroundBuild owns the job, including expiration.
@MainActor
private final class ForgePiP: NSObject, ObservableObject, AVPictureInPictureControllerDelegate,
                              AVPictureInPictureSampleBufferPlaybackDelegate {
    static let shared = ForgePiP()
    @Published private(set) var open = false
    @Published private(set) var error: String?
    private weak var runner: ChainRunner?
    private var controller: AVPictureInPictureController?
    private var layer: AVSampleBufferDisplayLayer?
    private var ticker: Task<Void, Never>?
    private var paused = false
    private var activated = false
    private var previous: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?

    func begin(_ chain: ChainRunner) {
        guard chain.running, !open else { return }
        error = nil
        let session = AVAudioSession.sharedInstance()
        previous = (session.category, session.mode, session.categoryOptions)
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try session.setActive(true)
            activated = true
        } catch {
            close()
            self.error = error.localizedDescription
            return
        }
        runner = chain
        paused = false
        open = true
        ticker = Task { [weak self] in
            var requested = false
            var ticks = 0
            while !Task.isCancelled, let self {
                guard let run = self.runner, run.running else { self.close(); return }
                if !self.paused, let screen = self.layer {
                    self.draw(ForgeFrame(run), on: screen)
                }
                if !requested, let pip = self.controller, pip.isPictureInPicturePossible {
                    requested = true
                    pip.startPictureInPicture()
                }
                if ticks >= 40 && self.controller?.isPictureInPictureActive != true {
                    self.close()
                    self.error = "iOS не открыла окно. Повтори попытку на экране сборки."
                    return
                }
                ticks += 1
                try? await Task.sleep(nanoseconds: self.controller?.isPictureInPictureActive == true ? 1_000_000_000 : 200_000_000)
            }
        }
    }

    func attach(_ screen: AVSampleBufferDisplayLayer) {
        guard open, controller == nil else { return }
        layer = screen
        screen.videoGravity = .resizeAspect
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: screen, playbackDelegate: self)
        controller = AVPictureInPictureController(contentSource: source)
        controller?.requiresLinearPlayback = true
        controller?.delegate = self
    }

    func close() {
        ticker?.cancel()
        ticker = nil
        controller?.delegate = nil
        controller?.stopPictureInPicture()
        controller = nil
        layer?.sampleBufferRenderer.flush()
        layer = nil
        runner = nil
        open = false
        let session = AVAudioSession.sharedInstance()
        if activated { try? session.setActive(false, options: .notifyOthersOnDeactivation) }
        if let old = previous { try? session.setCategory(old.0, mode: old.1, options: old.2) }
        previous = nil
        activated = false
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pip: AVPictureInPictureController) {
        if pip === controller { close() }
    }
    func pictureInPictureController(_ pip: AVPictureInPictureController, failedToStartPictureInPictureWithError failure: Error) {
        guard pip === controller else { return }
        close()
        error = failure.localizedDescription
    }
    func pictureInPictureController(_ pip: AVPictureInPictureController, setPlaying playing: Bool) {
        paused = !playing
        pip.invalidatePlaybackState()
    }
    func pictureInPictureControllerIsPlaybackPaused(_ pip: AVPictureInPictureController) -> Bool { paused }
    func pictureInPictureControllerTimeRangeForPlayback(_ pip: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }
    func pictureInPictureController(_ pip: AVPictureInPictureController, didTransitionToRenderSize size: CMVideoDimensions) {}
    func pictureInPictureController(_ pip: AVPictureInPictureController, skipByInterval interval: CMTime,
                                    completion completionHandler: @escaping () -> Void) { completionHandler() }

    private func draw(_ frame: ForgeFrame, on screen: AVSampleBufferDisplayLayer) {
        let renderer = screen.sampleBufferRenderer
        if renderer.requiresFlushToResumeDecoding { renderer.flush() }
        guard renderer.isReadyForMoreMediaData else { return }
        var pixel: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]]
        guard CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pixel) == 0,
              let pixel, paint(frame, pixel) else { return }
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixel,
            formatDescriptionOut: &format) == 0, let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var buffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixel,
            formatDescription: format, sampleTiming: &timing, sampleBufferOut: &buffer) == 0,
            let buffer else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true),
              CFArrayGetCount(attachments) > 0 else { return }
        let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(first, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        renderer.enqueue(buffer)
    }

    private func paint(_ frame: ForgeFrame, _ pixel: CVPixelBuffer) -> Bool {
        guard CVPixelBufferLockBaseAddress(pixel, []) == 0 else { return false }
        defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixel),
              let ctx = CGContext(data: base, width: 640, height: 360, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixel), space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        else { return false }
        ctx.translateBy(x: 0, y: 360)
        ctx.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }
        let mint = UIColor(red: 0.3, green: 0.93, blue: 0.72, alpha: 1)
        ctx.setFillColor(UIColor(white: 0.065, alpha: 1).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
        func line(_ text: String, _ y: CGFloat, _ size: CGFloat, _ color: UIColor) {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            (text as NSString).draw(in: CGRect(x: 32, y: y, width: 576, height: size * 1.35),
                withAttributes: [.font: UIFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold),
                                 .foregroundColor: color, .paragraphStyle: style])
        }
        line("NXForgeGG   ·   " + ForgeRules.thermal(frame.heat), 28, 30, frame.heat >= 2 ? .systemOrange : mint)
        line(frame.heading, 94, 38, .white)
        line(frame.detail, 155, 29, .lightGray)
        line("\(Int(frame.fraction * 100))%", 218, 44, .white)
        ctx.setFillColor(UIColor.darkGray.cgColor)
        ctx.fill(CGRect(x: 32, y: 298, width: 576, height: 18))
        ctx.setFillColor(mint.cgColor)
        ctx.fill(CGRect(x: 32, y: 298, width: 576 * CGFloat(frame.fraction), height: 18))
        return true
    }
}
