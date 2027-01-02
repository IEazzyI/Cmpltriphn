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
    @State private var source = UUID()
    @AppStorage("forge.pip.auto") private var automatic = true
    private var mine: Bool { monitor.owner == source }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !compact && BuildClock.shaderCounter(chain.stageText) != nil {
                Text(ForgeFrame(chain).detail).font(.subheadline.monospacedDigit())
                if BuildHeat.state >= 2 {
                    Text("Сильный нагрев может снизить скорость сборки.").font(.caption).foregroundStyle(.orange)
                }
            }
            if AVPictureInPictureController.isPictureInPictureSupported() {
                HStack(spacing: 12) {
                    if mine {
                        ForgePreview(monitor: monitor, source: source)
                            .frame(width: 112, height: 63)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Button {
                            if monitor.active { monitor.stop() }
                            else { monitor.begin(chain, source: source, manual: true, auto: compact && automatic) }
                        } label: {
                            Label(monitor.active ? "Закрыть PiP" : "Открыть PiP",
                                  systemImage: monitor.active ? "pip.exit" : "pip.enter")
                        }.buttonStyle(.bordered)
                        if mine { Text(monitor.status).font(.caption).foregroundStyle(.secondary) }
                    }
                }
                if compact {
                    Toggle("PiP при сворачивании", isOn: $automatic).font(.footnote)
                        .onChange(of: automatic) { _, on in
                            if on { prepare() } else { monitor.disableAuto(source) }
                        }
                }
                if let error = monitor.error { Text(error).font(.caption).foregroundStyle(.orange) }
            } else {
                Text("На этом устройстве PiP недоступен").font(.caption)
            }
        }
        .onAppear { prepare() }
        .onDisappear { monitor.detach(source) }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            prepare()
        }
    }

    private func prepare() {
        if compact && automatic && !monitor.active && !mine {
            monitor.begin(chain, source: source, manual: false, auto: true)
        }
    }
}

private struct ForgePreview: UIViewRepresentable {
    let monitor: ForgePiP
    let source: UUID
    final class Surface: UIView {
        override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
        var ready: ((AVSampleBufferDisplayLayer) -> Void)?
        override func didMoveToWindow() { super.didMoveToWindow(); connect() }
        override func layoutSubviews() { super.layoutSubviews(); connect() }
        private func connect() {
            guard window != nil, !bounds.isEmpty, let screen = layer as? AVSampleBufferDisplayLayer else { return }
            ready?(screen)
        }
    }
    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.ready = { [weak monitor, source] screen in monitor?.attach(screen, source: source) }
        return view
    }
    func updateUIView(_ uiView: Surface, context: Context) {}
}

@MainActor
private final class ForgePiP: NSObject, ObservableObject, AVPictureInPictureControllerDelegate,
                              AVPictureInPictureSampleBufferPlaybackDelegate {
    static let shared = ForgePiP()
    @Published private(set) var owner: UUID?
    @Published private(set) var active = false
    @Published private(set) var status = ""
    @Published private(set) var error: String?
    private weak var runner: ChainRunner?
    private var controller: AVPictureInPictureController?
    private var layer: AVSampleBufferDisplayLayer?
    private var ticker: Task<Void, Never>?
    private var paused = false
    private var auto = false
    private var starting = false
    private var manual = false
    private var deadline: TimeInterval = 0
    private var previous: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?

    func begin(_ chain: ChainRunner, source: UUID, manual: Bool, auto: Bool) {
        guard chain.running, !active, !starting, AVPictureInPictureController.isPictureInPictureSupported() else { return }
        if owner != nil && owner != source { close() }
        self.auto = auto
        self.manual = manual
        self.paused = false
        error = nil
        status = "Подготовка видео…"
        deadline = ProcessInfo.processInfo.systemUptime + 10
        if owner == source {
            controller?.canStartPictureInPictureAutomaticallyFromInline = auto
            controller?.invalidatePlaybackState()
            update()
            return
        }
        let session = AVAudioSession.sharedInstance()
        previous = (session.category, session.mode, session.categoryOptions)
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            fail("Аудиосессия PiP: " + error.localizedDescription)
            return
        }
        runner = chain
        owner = source
        RunJournal.app("PiP: prepare auto=\(auto) manual=\(manual)")
        ticker = Task { [weak self] in
            while !Task.isCancelled, let self, self.owner == source {
                self.update()
                let fast = self.manual || self.starting || self.controller?.isPictureInPicturePossible != true
                try? await Task.sleep(nanoseconds: fast && !self.active ? 200_000_000 : 1_000_000_000)
            }
        }
    }

    func attach(_ screen: AVSampleBufferDisplayLayer, source: UUID) {
        guard owner == source, screen !== layer, !active, !starting else { return }
        controller?.delegate = nil
        layer = screen
        screen.videoGravity = .resizeAspect
        let content = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: screen, playbackDelegate: self)
        let pip = AVPictureInPictureController(contentSource: content)
        controller = pip
        pip.requiresLinearPlayback = true
        pip.canStartPictureInPictureAutomaticallyFromInline = auto
        pip.delegate = self
        pip.invalidatePlaybackState()
        RunJournal.app("PiP: inline layer attached")
    }

    private func update() {
        guard let run = runner, run.running else { close(); return }
        if let screen = layer, !paused {
            if screen.sampleBufferRenderer.status == .failed {
                fail(screen.sampleBufferRenderer.error?.localizedDescription ?? "Ошибка видеопотока PiP")
                return
            }
            draw(ForgeFrame(run), on: screen)
        }
        guard !active else { return }
        let foreground = UIApplication.shared.applicationState == .active
        if !starting, let pip = controller, pip.isPictureInPicturePossible {
            if manual && foreground {
                starting = true
                status = "Открытие PiP…"
                RunJournal.app("PiP: manual start")
                pip.startPictureInPicture()
            } else if !manual && status != "Готово к сворачиванию" {
                status = "Готово к сворачиванию"
                RunJournal.app("PiP: ready")
            }
            return
        }
        if foreground && ProcessInfo.processInfo.systemUptime > deadline {
            fail(layer == nil ? "Экран PiP не подключён" : "iOS не открыла PiP. Нажми «Открыть PiP» ещё раз.")
        }
    }

    func disableAuto(_ source: UUID) {
        guard owner == source else { return }
        auto = false
        controller?.canStartPictureInPictureAutomaticallyFromInline = false
        if !active && !starting { close() }
    }

    func detach(_ source: UUID) {
        if owner == source && !active && !starting && UIApplication.shared.applicationState == .active { close() }
    }

    func stop() {
        if let pip = controller, pip.isPictureInPictureActive { pip.stopPictureInPicture() }
        else { close() }
    }

    private func fail(_ message: String) {
        RunJournal.app("PiP: " + message)
        close()
        error = message
    }

    private func close() {
        ticker?.cancel()
        ticker = nil
        controller?.delegate = nil
        controller?.stopPictureInPicture()
        controller = nil
        layer?.sampleBufferRenderer.flush()
        layer = nil
        runner = nil
        owner = nil
        starting = false
        active = false
        manual = false
        if let old = previous {
            let session = AVAudioSession.sharedInstance()
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try? session.setCategory(old.0, mode: old.1, options: old.2)
            previous = nil
        }
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ pip: AVPictureInPictureController) {
        guard pip === controller else { return }
        starting = true
        deadline = ProcessInfo.processInfo.systemUptime + 10
        RunJournal.app("PiP: starting")
    }
    func pictureInPictureControllerDidStartPictureInPicture(_ pip: AVPictureInPictureController) {
        guard pip === controller else { return }
        starting = false
        manual = false
        active = true
        status = "Окно открыто"
        RunJournal.app("PiP: active")
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ pip: AVPictureInPictureController) {
        guard pip === controller else { return }
        RunJournal.app("PiP: stopped")
        if auto && runner?.running == true && (layer?.delegate as? UIView)?.window != nil {
            active = false
            starting = false
            paused = false
            deadline = ProcessInfo.processInfo.systemUptime + 10
            status = "Подготовка видео…"
            pip.invalidatePlaybackState()
        } else { close() }
    }
    func pictureInPictureController(_ pip: AVPictureInPictureController, failedToStartPictureInPictureWithError failure: Error) {
        guard pip === controller else { return }
        let e = failure as NSError
        fail("PiP: \(e.domain) \(e.code) — \(e.localizedDescription)")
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
