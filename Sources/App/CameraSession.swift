import AVFoundation
import CoreImage
import CoreVideo
import Foundation

// Capture configuration lives on sessionQueue; models/pixels on processingQueue.
// CMIO publishing runs in an isolated XPC service; the browser feed encodes on its own queue.
// Lifecycle is main-actor isolated.
final class CameraSession: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let sessionQueue = DispatchQueue(label: "local.lockedgaze.capture")
    private let deliveryQueue = DispatchQueue(label: "local.lockedgaze.delivery", qos: .userInitiated)
    private let processingQueue = DispatchQueue(label: "local.lockedgaze.processing", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let modelQueue = DispatchQueue(label: "local.lockedgaze.models", qos: .userInitiated)
    private let capture = AVCaptureSession()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var pipeline: LGFramePipeline?
    private var modelStore: ModelStore?
    private let publisher = CameraPublisherClient()
    private let preview: PreviewFeed
    private let browser: BrowserFeed?
    private var publishing = true
    private var correcting = true
    private var pipelineWarm = false
    private var modelFailure: Error?
    /// Gaze micro-movements for the corrected picture; nil holds the gaze straight on the camera.
    private var gazeMotion: GazeMicroMotion?
    @MainActor private var wantsCorrection = true
    private var inputPool: CVPixelBufferPool?
    private var outputPool: CVPixelBufferPool?
    private var failureReported = false
    private var processingGeneration = 0
    private struct Frame { let buffer: CVPixelBuffer; let receivedAt: TimeInterval }
    private var worker: LatestFrameWorker<Frame>!
    // Away, all on processingQueue. While Away plays the source camera is stopped and
    // a timer draws and publishes its frames. A crossfade leads into Away, a `ConnectionGlitch` back.
    private enum AwayStage: Equatable {
        case none
        /// Live frames fade into Away; the camera stops when the fade completes.
        case entering(step: Int)
        case playing
        /// The camera restarted; negative steps skip its first frames while exposure settles.
        case leaving(step: Int)
        var isEntering: Bool {
            switch self { case .entering: return true; default: return false }
        }
    }
    private enum AwayOutput { case live, shown(CVPixelBuffer), hidden }
    private static let awayWarmUpFrames = 10
    /// Seconds without a live frame after which the way back from Away repeats its last picture.
    private static let awayHoldAfter: TimeInterval = 0.1
    /// Extra seconds for a camera whose frames already arrive when the wait for it ends.
    private static let awayFinishTime: TimeInterval = 3
    private var away = AwayStage.none
    private var player: AwayPlayer?
    private var awayTimer: DispatchSourceTimer?
    private var entered: CheckedContinuation<Void, Never>?
    /// Called with true once leaving Away reaches the live picture, false when it gives up.
    private var left: ((Bool) -> Void)?
    /// Looks for the two frames Away is made from, while the person looks at the dot.
    private var momentCapture: AwayMomentCapture?
    private var awaySettings = AwaySettings()
    private var glitch: ConnectionGlitch?
    private var glitchedAt: TimeInterval = 0
    /// The chosen source camera of this session; nil follows the system.
    @MainActor private var sourceID: String?
    @MainActor private var observers: [NSObjectProtocol] = []
    @MainActor private var generation = 0
    @MainActor var onFailure: ((Error) -> Void)?

    init(preview: PreviewFeed, browser: BrowserFeed? = nil) {
        self.preview = preview
        self.browser = browser
        super.init()
        worker = LatestFrameWorker(queue: processingQueue) { [weak self] frame in self?.process(frame) }
    }

    /// Pass-through and Locked Gaze switch here, frame by frame, without restarting capture.
    @MainActor func setCorrection(_ on: Bool) {
        wantsCorrection = on
        processingQueue.async { self.correcting = on }
    }

    /// Without `publishing`, frames feed only the preview; the virtual camera stays untouched.
    @MainActor func start(models: URL, sourceID: String? = nil, publishing: Bool = true) async throws {
        generation += 1
        let token = generation
        self.sourceID = sourceID
        let allowed: Bool
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: allowed = true
        case .notDetermined: allowed = await AVCaptureDevice.requestAccess(for: .video)
        default: allowed = false
        }
        guard generation == token else { throw CancellationError() }
        guard allowed else { throw GazeError.message(String(localized: "Turn on Locked Gaze in System Settings > Privacy & Security > Camera.")) }
        do {
            // Locked Gaze waits for the models, so a call never sees an uncorrected frame.
            // Pass-through starts at once and loads them in the background for an instant switch.
            let modelsFirst = wantsCorrection || !publishing
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                processingQueue.async {
                    do {
                        if modelsFirst {
                            let store = try ModelStore(directory: models)
                            self.modelStore = store; self.pipeline = LGFramePipeline(models: store)
                        }
                        self.inputPool = try Self.makePool(); self.outputPool = try Self.makePool()
                        self.failureReported = false
                        self.modelFailure = nil
                        self.pipelineWarm = false
                        self.publishing = publishing
                        self.processingGeneration = token
                        continuation.resume()
                    } catch { continuation.resume(throwing: error) }
                }
            }
            guard generation == token else { throw CancellationError() }
            if !modelsFirst { loadModelsInBackground(models, token: token) }
            if publishing {
                try await StartupRetry.run {
                    guard self.generation == token else { throw CancellationError() }
                    try await self.publisher.start()
                }
            }
            try Task.checkCancellation()
            guard generation == token else { throw CancellationError() }
            await withCheckedContinuation { continuation in
                processingQueue.async { self.worker.begin(); continuation.resume() }
            }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                sessionQueue.async { continuation.resume(with: Result { try self.connectCamera(sourceID) }) }
            }
            guard generation == token else { throw CancellationError() }
            let running = await withCheckedContinuation { continuation in
                sessionQueue.async { self.capture.startRunning(); continuation.resume(returning: self.capture.isRunning) }
            }
            guard generation == token else { throw CancellationError() }
            guard running else { throw GazeError.message(String(localized: "The camera could not start.")) }
            for name in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: capture, queue: nil) { [weak self] _ in
                    self?.reportFailure(GazeError.message(String(localized: "The camera stream was interrupted. Reconnect your camera and choose the mode again.")), token: token)
                })
            }
            observers.append(NotificationCenter.default.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: nil) { [weak self] notification in
                guard let self, let removed = notification.object as? AVCaptureDevice else { return }
                let removedID = removed.uniqueID
                self.sessionQueue.async {
                    if self.capture.inputs.compactMap({ $0 as? AVCaptureDeviceInput }).contains(where: { $0.device.uniqueID == removedID }) {
                        self.reportFailure(GazeError.message(String(localized: "The source camera was disconnected.")), token: token)
                    }
                }
            })
        } catch { await stop(); throw error }
    }
    @MainActor func stop() async {
        generation += 1
        worker.stop()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }; observers.removeAll()
        await withCheckedContinuation { continuation in
            sessionQueue.async {
                self.capture.stopRunning()
                self.videoOutput.setSampleBufferDelegate(nil, queue: nil)
                self.worker.stop()
                self.capture.beginConfiguration()
                for input in self.capture.inputs { self.capture.removeInput(input) }
                for output in self.capture.outputs { self.capture.removeOutput(output) }
                self.capture.commitConfiguration()
                self.processingQueue.async {
                    self.awayTimer?.cancel(); self.awayTimer = nil; self.player = nil; self.glitch = nil; self.away = .none
                    self.entered?.resume(); self.entered = nil
                    self.left?(false); self.left = nil
                    self.momentCapture?.cancel(CancellationError()); self.momentCapture = nil
                    self.publisher.stop(); self.pipeline?.reset(); self.pipeline = nil; self.modelStore = nil
                    self.inputPool = nil; self.outputPool = nil
                    self.processingGeneration = 0; self.modelFailure = nil
                    continuation.resume()
                }
            }
        }
    }
    // MARK: Away

    /// Waits until the person has looked at the camera's picture calmly and blinked once, and
    /// returns those two frames. The call sees the live picture meanwhile.
    @MainActor func captureAwayMoment(settings: AwayMomentPicker.Settings) async throws -> AwayMoment {
        let token = generation
        return try await withCheckedThrowingContinuation { continuation in
            processingQueue.async {
                guard self.processingGeneration == token, token != 0, self.away == .none, self.momentCapture == nil else {
                    continuation.resume(throwing: GazeError.message(String(localized: "Away could not start. Choose it again.")))
                    return
                }
                let capture = AwayMomentCapture(settings: settings) { continuation.resume(with: $0) }
                self.momentCapture = capture
                // A camera that stops sending frames would otherwise never end the wait.
                self.processingQueue.asyncAfter(deadline: .now() + settings.timeout + 3) {
                    guard self.momentCapture === capture else { return }
                    self.momentCapture = nil
                    capture.cancel(GazeError.message(String(localized: "The camera stopped sending frames. Choose Away again.")))
                }
            }
        }
    }

    /// The avatar of the moment Away shows is ready: the still photo begins to move.
    @MainActor func showAvatar(_ avatar: AwayAvatar) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            processingQueue.async { continuation.resume(with: Result { try self.player?.begin(avatar) }) }
        }
    }

    /// Fades the live picture into the photo of `moment`, then stops the source camera. The photo
    /// begins to move with `showAvatar`. A timer keeps the virtual camera supplied: without
    /// frames it turns black after `staleAfter`.
    /// `sound` listens to the call until Away ends.
    @MainActor func enterAway(_ moment: AwayMoment, direction: WritingDirection, settings: AwaySettings, sound: CallSound) async throws {
        let token = generation
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            processingQueue.async {
                guard self.processingGeneration == token, token != 0, self.away == .none, let models = self.modelStore,
                      let player = try? AwayPlayer(moment: moment, models: models, direction: direction, settings: settings, hearing: { sound.hearing }) else {
                    continuation.resume(); return
                }
                self.awaySettings = settings
                self.player = player
                self.away = .entering(step: 0)
                self.entered = continuation
                // Without live frames (a stalled camera) Away starts after a moment anyway.
                self.processingQueue.asyncAfter(deadline: .now() + 1) {
                    if case .entering = self.away, self.processingGeneration == token { self.beginPlaying() }
                }
            }
        }
        let playing = await withCheckedContinuation { continuation in
            processingQueue.async { continuation.resume(returning: self.away == .playing) }
        }
        guard generation == token else { throw CancellationError() }
        guard playing else { throw GazeError.message(String(localized: "Away could not start. Choose it again.")) }
        await withCheckedContinuation { continuation in
            sessionQueue.async { self.capture.stopRunning(); continuation.resume() }
        }
    }

    /// Connects the source camera anew. Away keeps playing until the camera sends a steady
    /// picture, then gives way to it through a `ConnectionGlitch`; returns once the live picture
    /// is back. A camera that does not come back is stopped again and leaves Away playing.
    @MainActor func leaveAway() async throws {
        let token = generation
        await withCheckedContinuation { continuation in
            processingQueue.async {
                if self.away == .playing { self.away = .leaving(step: -Self.awayWarmUpFrames); self.pipelineWarm = false }
                continuation.resume()
            }
        }
        var failure: Error = GazeError.message(String(localized: "The source camera did not send a picture, so Away keeps playing. Choose the mode again, or choose Off."))
        do {
            if try await CameraReturn.run(connect: { try await self.restartCamera(token: token) },
                                          isLive: { await self.livePicture(within: $0, token: token) }) { return }
        } catch { failure = error }
        guard generation == token else { throw CancellationError() }
        // The picture may have come back at the last moment.
        let gaveUp = await withCheckedContinuation { continuation in
            processingQueue.async {
                guard case .leaving = self.away, self.processingGeneration == token else { continuation.resume(returning: false); return }
                self.beginPlaying()
                continuation.resume(returning: true)
            }
        }
        guard generation == token else { throw CancellationError() }
        guard gaveUp else { return }
        await withCheckedContinuation { continuation in
            sessionQueue.async { self.capture.stopRunning(); continuation.resume() }
        }
        throw failure
    }

    /// One step on `sessionQueue`, so a `stop` that follows always finds the camera to stop.
    @MainActor private func restartCamera(token: Int) async throws {
        guard generation == token else { throw CancellationError() }
        let sourceID = sourceID
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            sessionQueue.async {
                continuation.resume(with: Result {
                    self.capture.stopRunning()
                    try self.connectCamera(sourceID)
                    self.capture.startRunning()
                    guard self.capture.isRunning else {
                        throw GazeError.message(String(localized: "The source camera could not start again. Choose the mode again, or choose Off."))
                    }
                })
            }
        }
        guard generation == token else { throw CancellationError() }
    }

    /// Waits until Away has given way to the live picture.
    @MainActor private func livePicture(within seconds: TimeInterval, token: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            processingQueue.async {
                guard case .leaving = self.away, self.processingGeneration == token else {
                    continuation.resume(returning: self.away == .none); return
                }
                let reply = ReplyOnce<Bool> { continuation.resume(returning: $0) }
                self.left = { reply.finish($0) }
                self.processingQueue.asyncAfter(deadline: .now() + seconds) {
                    // A camera that already sends frames gets the time to finish.
                    guard case .leaving(let step) = self.away, step > -Self.awayWarmUpFrames else { return reply.finish(false) }
                    self.processingQueue.asyncAfter(deadline: .now() + Self.awayFinishTime) { reply.finish(false) }
                }
            }
        }
    }

    /// Replaces the camera and the output of the capture session. Runs on `sessionQueue`.
    private func connectCamera(_ sourceID: String?) throws {
        let input = try AVCaptureDeviceInput(device: try Self.physicalCamera(sourceID: sourceID))
        capture.beginConfiguration()
        defer { capture.commitConfiguration() }
        for input in capture.inputs { capture.removeInput(input) }
        for output in capture.outputs { capture.removeOutput(output) }
        capture.sessionPreset = .hd1280x720
        guard capture.canAddInput(input), capture.canAddOutput(videoOutput) else { throw GazeError.message(String(localized: "Could not connect to the camera.")) }
        capture.addInput(input)
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: deliveryQueue)
        capture.addOutput(videoOutput)
        if let connection = videoOutput.connection(with: .video), connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false; connection.isVideoMirrored = false
        }
    }

    /// The frame to show for a live frame, while Away begins or ends.
    private func awayOutput(live: CVPixelBuffer?, pool: CVPixelBufferPool) throws -> AwayOutput {
        switch away {
        case .none, .playing: return .live
        case .entering(let step):
            guard let player, let live else { return .live }
            let fade = awaySettings.fadeFrames, drawn = try player.next()
            if step + 1 >= fade { beginPlaying() } else { away = .entering(step: step + 1) }
            guard let blended = allocate(pool),
                  PixelCopy.blendBGRA(live, toward: drawn, weight: Self.fadeWeight(step: step, of: fade), into: blended) else { return .live }
            return .shown(blended)
        case .leaving(let step):
            guard let player, let live else { return .hidden }
            if step < 0 { away = .leaving(step: step + 1); return .hidden }
            if glitch == nil {
                var random = SystemRandomNumberGenerator()
                glitch = ConnectionGlitch(from: try player.next(), settings: awaySettings.glitch, random: &random)
            }
            // All pictures are in use for a moment: this frame is skipped.
            guard let picture = allocate(pool) else { return .hidden }
            away = .leaving(step: step + 1)
            glitchedAt = ProcessInfo.processInfo.systemUptime
            // Without memory for the glitch the live picture returns at once.
            let drawn = glitch?.next(live: live, into: picture) ?? false
            if !drawn || glitch?.isOver != false {
                awayTimer?.cancel(); awayTimer = nil
                away = .none; self.player = nil; glitch = nil
                left?(true); left = nil
            }
            return drawn ? .shown(picture) : .live
        }
    }

    /// Weight of the incoming picture at `step` of a fade, strictly between 0 and 1.
    private static func fadeWeight(step: Int, of steps: Int) -> Float { Float(step + 1) / Float(steps + 1) }

    private func beginPlaying() {
        away = .playing
        glitch = nil
        entered?.resume(); entered = nil
        awayTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: processingQueue)
        timer.schedule(deadline: .now(), repeating: CameraContract.frameDuration.seconds, leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.awayTick() }
        timer.resume()
        awayTimer = timer
    }

    /// One Away frame to every consumer of the live picture.
    private func awayTick() {
        guard !failureReported, let player else { return }
        switch away {
        case .playing: break
        case .leaving where glitch == nil: break
        // The camera pauses on the way back: its last picture stays on screen.
        case .leaving where ProcessInfo.processInfo.systemUptime - glitchedAt > Self.awayHoldAfter: break
        default: return
        }
        autoreleasepool {
            do {
                let frame: CVPixelBuffer
                if let glitch {
                    guard let outputPool, let held = allocate(outputPool), glitch.hold(into: held) else { return }
                    frame = held
                } else { frame = try player.next() }
                if publishing { try publisher.send(frame) }
                if let browser, browser.isWanted { browser.submit(frame, capturedAt: Date().timeIntervalSince1970 * 1000) }
                if preview.isEnabled { preview.submit(original: frame, corrected: frame) }
            } catch {
                failureReported = true
                awayTimer?.cancel(); awayTimer = nil
                deliverFailure(error, token: processingGeneration)
            }
        }
    }

    static func availableCameras() -> [AVCaptureDevice] {
        let discovered = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera], mediaType: .video, position: .unspecified).devices
        let choices = CameraSelection.available(discovered.map {
            CameraChoice(id: $0.uniqueID, name: $0.localizedName, connected: $0.isConnected)
        }, virtualID: CameraContract.deviceUID)
        return choices.compactMap { choice in discovered.first { $0.uniqueID == choice.id } }
    }
    private static func physicalCamera(sourceID: String?) throws -> AVCaptureDevice {
        let available = availableCameras()
        let id = try CameraSelection.select(available.map {
            CameraChoice(id: $0.uniqueID, name: $0.localizedName, connected: $0.isConnected)
        }, requested: sourceID, preferred: [AVCaptureDevice.userPreferredCamera?.uniqueID,
                                           AVCaptureDevice.systemPreferredCamera?.uniqueID].compactMap { $0 })
        return available.first { $0.uniqueID == id }!
    }
    private static func makePool() throws -> CVPixelBufferPool {
        var pool: CVPixelBufferPool?
        let attributes: [String: Any] = [kCVPixelBufferWidthKey as String: CameraContract.width,
            kCVPixelBufferHeightKey as String: CameraContract.height, kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:], kCVPixelBufferMetalCompatibilityKey as String: true]
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess, let pool else { throw GazeError.technical("Cannot allocate frame pool") }
        return pool
    }
    private func allocate(_ pool: CVPixelBufferPool) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferPoolAllocationThresholdKey: 4] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, attributes, &buffer) == kCVReturnSuccess else { return nil }
        return buffer
    }
    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sample) else { return }
        worker.submit(Frame(buffer: buffer, receivedAt: ProcessInfo.processInfo.systemUptime))
    }
    /// Switches the gaze between straight and natural micro-movements; takes effect on the next frame.
    func setGaze(_ style: GazeStyle, direction: WritingDirection) {
        processingQueue.async {
            if style == .straight { self.gazeMotion = nil }
            else if self.gazeMotion?.direction != direction { self.gazeMotion = GazeMicroMotion(direction: direction) }
        }
    }
    private func loadModelsInBackground(_ models: URL, token: Int) {
        modelQueue.async {
            let loaded = Result { () throws -> (ModelStore, LGFramePipeline) in
                let store = try ModelStore(directory: models)
                return (store, LGFramePipeline(models: store))
            }
            self.processingQueue.async {
                guard self.processingGeneration == token, self.pipeline == nil else { return }
                switch loaded {
                case .success(let (store, pipeline)): self.modelStore = store; self.pipeline = pipeline
                case .failure(let error): self.modelFailure = error
                }
            }
        }
    }
    private func process(_ frame: Frame) {
        guard !failureReported, let inputPool, let outputPool,
              ProcessInfo.processInfo.systemUptime - frame.receivedAt < CameraContract.staleAfter else { return }
        // The camera is stopping for Away: a frame still in flight is dropped.
        if away == .playing { return }
        let cameraBuffer = frame.buffer
        autoreleasepool {
            do {
                if correcting, pipeline == nil, let modelFailure { throw modelFailure }
                let input: CVPixelBuffer
                if CVPixelBufferGetWidth(cameraBuffer) == CameraContract.width && CVPixelBufferGetHeight(cameraBuffer) == CameraContract.height { input = cameraBuffer }
                else {
                    guard let normalized = allocate(inputPool) else { return }
                    let image = CIImage(cvPixelBuffer: cameraBuffer)
                    let scale = min(CGFloat(CameraContract.width) / image.extent.width, CGFloat(CameraContract.height) / image.extent.height)
                    let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                    let centered = scaled.transformed(by: CGAffineTransform(translationX: (CGFloat(CameraContract.width) - scaled.extent.width) / 2, y: (CGFloat(CameraContract.height) - scaled.extent.height) / 2))
                    let background = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: CameraContract.width, height: CameraContract.height))
                    context.render(centered.composited(over: background), to: normalized)
                    input = normalized
                }
                // Inference runs for Locked Gaze, and in Pass-through only while the preview shows it
                // or Away looks for its photo.
                var corrected: CVPixelBuffer?
                if let pipeline, correcting || preview.isEnabled || momentCapture != nil, let output = allocate(outputPool) {
                    if !pipelineWarm { pipeline.reset(); pipelineWarm = true }
                    let gaze = gazeMotion?.offset(at: frame.receivedAt) ?? GazeMicroMotion.Offset(pitch: 0, yaw: 0)
                    pipeline.setGazeOffsetPitch(Float(gaze.pitch), yaw: Float(gaze.yaw))
                    try pipeline.processPixelBuffer(input, into: output)
                    corrected = output
                } else { pipelineWarm = false }
                // What the virtual camera shows of the live picture.
                let live = correcting && pipeline != nil ? corrected : input
                let output = try awayOutput(live: live, pool: outputPool)
                if case .hidden = output { return }
                var blended: CVPixelBuffer?
                if case .shown(let buffer) = output { blended = buffer }
                if publishing && ProcessInfo.processInfo.systemUptime - frame.receivedAt < CameraContract.staleAfter {
                    if let blended {
                        try publisher.send(blended)
                    } else if correcting && pipeline != nil {
                        if let corrected { try publisher.send(corrected) }
                    } else if let original = allocate(outputPool), PixelCopy.bgra(from: input, to: original) {
                        // Pass-through, or Locked Gaze while its models are still loading.
                        try publisher.send(original)
                    }
                }
                // The browser camera shows what the virtual camera would show.
                if let browser, browser.isWanted, let shown = blended ?? live {
                    let age = ProcessInfo.processInfo.systemUptime - frame.receivedAt
                    browser.submit(shown, capturedAt: (Date().timeIntervalSince1970 - age) * 1000)
                }
                if let corrected { preview.submit(original: input, corrected: blended ?? corrected) }
                // Without the models yet (Pass-through still loading them) the capture waits.
                if away == .none, let capture = momentCapture, corrected != nil,
                   !capture.add(input, points: pipeline?.lastPoints, at: frame.receivedAt) { momentCapture = nil }
            } catch {
                failureReported = true
                worker.stop()
                self.deliverFailure(error, token: self.processingGeneration)
            }
        }
    }
    private func deliverFailure(_ error: Error, token: Int) {
        DispatchQueue.main.async {
            guard self.generation == token else { return }
            self.onFailure?(error)
        }
    }
    private func reportFailure(_ error: Error, token: Int) {
        processingQueue.async {
            // While Away plays the source camera is not needed; leaving Away reports it.
            // While Away is being left, leaveAway reports a camera that does not come back.
            guard token == self.processingGeneration, !self.failureReported, self.away == .none || self.away.isEntering else { return }
            self.worker.stop()
            self.failureReported = true
            self.deliverFailure(error, token: token)
        }
    }
}
