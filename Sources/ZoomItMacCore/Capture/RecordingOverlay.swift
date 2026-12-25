import AppKit

/// One request for a rendered zoom/draw frame. The canvas is a snapshot of
/// one display. The camera and laser use global, bottom-left AppKit points.
@MainActor
struct RecordingOverlay {
    struct Laser {
        let frame: CGRect
        let view: LaserPointerView
    }

    let displayID: CGDirectDisplayID
    let screenFrame: CGRect
    let snapshot: () -> CGImage?
    let laser: Laser?

    /// A nil frame leaves the recorder on its normal ScreenCaptureKit path.
    func image(for recordedDisplayID: CGDirectDisplayID, sourceRect: CGRect?, webcam: WebcamRecordingFrame?) -> CGImage? {
        guard displayID == recordedDisplayID, screenFrame.width > 0, let canvas = snapshot() else { return nil }

        // Crop exactly once, including when a layer is hidden or on another
        // display. Use the rounded pixel bounds for both layers' origins.
        let bounds = CGRect(x: 0, y: 0, width: canvas.width, height: canvas.height)
        let scale = CGFloat(canvas.width) / screenFrame.width
        let pixels = sourceRect.map {
            $0.applying(CGAffineTransform(scaleX: scale, y: scale)).integral.intersection(bounds)
        } ?? bounds
        guard !pixels.isEmpty,
              let background = pixels == bounds ? canvas : canvas.cropping(to: pixels) else { return nil }
        let area = CGRect(
            x: screenFrame.minX + pixels.minX / scale,
            y: screenFrame.minY + (bounds.height - pixels.maxY) / scale,
            width: pixels.width / scale,
            height: pixels.height / scale
        )
        let camera = webcam.flatMap { $0.frame.intersection(area).isEmpty ? nil : $0 }
        let pointer = laser.flatMap { $0.frame.intersection(area).isEmpty ? nil : $0 }
        guard camera != nil || pointer != nil,
              let context = CGContext(
                data: nil, width: background.width, height: background.height,
                bitsPerComponent: 8, bytesPerRow: 0,
                space: background.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return background }

        context.draw(background, in: CGRect(origin: .zero, size: pixels.size))
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -area.minX, y: -area.minY)

        // Match the windows' order on screen, including over a full-size camera.
        if let camera {
            drawWebcam(camera, in: context)
        }
        if let pointer {
            context.translateBy(x: pointer.frame.minX, y: pointer.frame.minY)
            pointer.view.renderContents(in: context)
        }
        return context.makeImage() ?? background
    }

    private func drawWebcam(_ webcam: WebcamRecordingFrame, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        let frame = webcam.frame
        context.addPath(CGPath(roundedRect: frame, cornerWidth: webcam.cornerRadius,
                               cornerHeight: webcam.cornerRadius, transform: nil))
        context.clip()
        context.interpolationQuality = .high

        // Aspect-fill the entire camera frame before the region clips it.
        let image = webcam.image
        let scale = max(frame.width / CGFloat(image.width), frame.height / CGFloat(image.height))
        let width = CGFloat(image.width) * scale
        let height = CGFloat(image.height) * scale
        context.draw(image, in: CGRect(x: frame.midX - width / 2, y: frame.midY - height / 2,
                                       width: width, height: height))
    }
}
