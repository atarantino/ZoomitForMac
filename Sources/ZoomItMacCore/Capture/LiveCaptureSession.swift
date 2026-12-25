import CoreImage
import CoreMedia
@preconcurrency import ScreenCaptureKit

/// A CGImage that is safe to hand across concurrency domains. CGImage is an
/// immutable, thread-safe Core Foundation type, but it is not formally Sendable,
/// so this box carries it from the capture queue to the main actor.
struct SendableCGImage: @unchecked Sendable {
    let image: CGImage
}

/// Streams a live, continuously updating image of a display via ScreenCaptureKit.
///
/// macOS has no public third-party magnification API equivalent to Windows'
/// `magnification.dll`, so live zoom is implemented by capturing the screen with
/// `SCStream` and magnifying each delivered frame in the overlay. Only the
/// overlay, camera and laser windows are excluded from the magnified image.
final class LiveCaptureSession: NSObject, SCStreamOutput, @unchecked Sendable {
    @MainActor private var stream: SCStream?
    @MainActor private var captureDisplay: SCDisplay?
    @MainActor private var filters: LiveCaptureFilters?
    @MainActor private var excludedIDs: Set<Int> = []
    @MainActor private(set) var shutdown: Task<Void, Never>?
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let sampleQueue = DispatchQueue(label: "com.zoomitmac.livecapture")
    private let frameHandler: @MainActor (CGImage) -> Void

    /// - Parameter frameHandler: invoked on the main actor with each new frame.
    init(frameHandler: @escaping @MainActor (CGImage) -> Void) {
        self.frameHandler = frameHandler
        super.init()
    }

    @MainActor
    func start(
        display: DisplayDescriptor,
        prepareOverlay: @escaping @MainActor () async throws -> Void,
        exclusions: @escaping @MainActor () -> LiveCaptureExclusions,
        completion: @escaping @MainActor (Result<Void, Error>) -> Void
    ) {
        // Publish the start task synchronously. On failure, remove the session
        // from its owner before any waiting laser can observe the error.
        filters = LiveCaptureFilters {
            do {
                try Task.checkCancellation()
                try await prepareOverlay()
                try Task.checkCancellation()
                try await self.startStream(display: display, exclusions: exclusions)
                try Task.checkCancellation()
                completion(.success(()))
            } catch {
                completion(.failure(error))
                throw error
            }
        }
    }

    @MainActor
    private func startStream(display: DisplayDescriptor, exclusions: @MainActor () -> LiveCaptureExclusions) async throws {
        let (captureDisplay, ownWindows) = try await LiveCaptureExclusions.resolveInitial(exclusions, id: \SCWindow.windowID) {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let captureDisplay = content.displays.first(where: { $0.displayID == display.id }) else {
                throw ScreenCaptureError.displayNotFound
            }
            return (captureDisplay, content.windows)
        }
        try Task.checkCancellation()
        let filter = SCContentFilter(display: captureDisplay, excludingWindows: ownWindows)

        let configuration = SCStreamConfiguration()
        configuration.width = Int(display.frame.width * display.scaleFactor)
        configuration.height = Int(display.frame.height * display.scaleFactor)
        configuration.showsCursor = false
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.queueDepth = 3
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)

        self.captureDisplay = captureDisplay
        let stream = SCStream(filter: filter, configuration: configuration, delegate: nil)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        self.stream = stream
        try await stream.startCapture()
        excludedIDs = Set(ownWindows.map { Int($0.windowID) })
    }

    /// Replaces the excluded windows on a running stream, for ZoomIt windows
    /// that appear after live zoom started (the laser pointer).
    @MainActor
    func updateExcludedWindows(_ exclusions: @escaping @MainActor () -> LiveCaptureExclusions) async throws {
        guard let filters else { throw CancellationError() }
        try await filters.replace(exclusions, discover: {
            // A transparent laser isn't counted as an on-screen window.
            try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false).windows
        }) { [self] request, windows in
            guard let stream, let captureDisplay else { throw CancellationError() }
            let excluded = try request.resolve(windows, id: \.windowID, preserving: excludedIDs)
            try await stream.updateContentFilter(SCContentFilter(display: captureDisplay, excludingWindows: excluded))
            excludedIDs = Set(excluded.map { Int($0.windowID) })
        }
    }

    @MainActor
    func stop() {
        guard let filters else { return }
        self.filters = nil
        filters.cancel()
        shutdown = Task {
            await filters.waitForCompletion()
            guard let stream else { return }
            self.stream = nil
            captureDisplay = nil
            try? await stream.stopCapture()
        }
    }

    // MARK: - SCStreamOutput

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              sampleBuffer.isValid,
              let pixelBuffer = sampleBuffer.imageBuffer else { return }

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return }

        let boxed = SendableCGImage(image: cgImage)
        Task { @MainActor [weak self] in
            guard let self, let filters = self.filters, filters.acceptsFrame(from: stream, current: self.stream) else { return }
            self.frameHandler(boxed.image)
        }
    }
}
