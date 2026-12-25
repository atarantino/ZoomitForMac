import AppKit
import Testing
@testable import ZoomItMacCore

/// A one-shot rendezvous keeps these tests independent of timer resolution
/// and task scheduling. Nothing creates a real stream, window or event tap.
@MainActor
private final class Gate {
    private var open = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !open else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func release() {
        open = true
        waiter?.resume()
        waiter = nil
    }
}

@MainActor
struct LiveCaptureTests {
    private enum Failure: Error { case startup, filter }

    @Test func laserWaitsForStartupAndACompleteFilter() async {
        let start = Gate()
        let queued = Gate()
        var events: [String] = []
        let filters = LiveCaptureFilters {
            await start.wait()
            events.append("started")
        }
        var attempts = 0
        let pending = LaserPointerController.prepareWindow(30) { number in
            let update = filters.replace {
                attempts += 1
                // ScreenCaptureKit hasn't listed the transparent window yet.
                let available: [CGWindowID] = attempts == 1 ? [10, 20] : [10, 20, 30, 40]
                let request = LiveCaptureExclusions(overlay: 10, webcam: 20, laser: number)
                let matched = try request.resolve(available, id: \.self)
                #expect(matched == [10, 20, 30])
                events.append("excluded")
            }
            queued.release()
            try await update.value
        } reveal: {
            events.append("visible")
        } failed: { _ in
            Issue.record("A transiently missing window should recover")
        }
        await queued.wait()
        #expect(events.isEmpty)
        start.release()
        await pending.value
        #expect(attempts == 2)
        #expect(events == ["started", "excluded", "visible"])
    }

    @Test func rapidToggleSerializesNonCancellableUpdates() async {
        let filters = LiveCaptureFilters {}
        let firstInFlight = Gate()
        let finishFirst = Gate()
        let secondQueued = Gate()
        var applied: [Int] = []
        var visible: [Int] = []
        func toggleOn(_ id: Int) -> Task<Void, Never> {
            LaserPointerController.prepareWindow(id) { number in
                let task = filters.replace {
                    if number == 1 {
                        firstInFlight.release()
                        await finishFirst.wait()
                    }
                    applied.append(number)
                }
                if number == 2 { secondQueued.release() }
                try await task.value
            } reveal: {
                visible.append(id)
            } failed: { _ in
                Issue.record("A superseded laser must not stop its replacement")
            }
        }

        let first = toggleOn(1)
        await firstInFlight.wait()
        first.cancel()
        let second = toggleOn(2)
        await secondQueued.wait()
        #expect(visible.isEmpty)
        finishFirst.release()
        await first.value
        await second.value
        #expect(applied == [1, 2])
        #expect(visible == [2])
    }

    @Test func failedFilterNeverRevealsAndDoesNotPoisonLaterRequests() async throws {
        let filters = LiveCaptureFilters {}
        var attempts = 0
        var failures = 0
        var visible = false
        let failed = LaserPointerController.prepareWindow(11) { _ in
            try await filters.replace {
                attempts += 1
                throw Failure.filter
            }.value
        } reveal: {
            visible = true
        } failed: { error in
            #expect(error is Failure)
            failures += 1
        }
        await failed.value
        #expect(!visible && failures == 1 && attempts == 2)
        try await filters.replace { attempts += 1 }.value
        #expect(attempts == 3)
    }

    @Test func failedStartupAndShutdownBlockReplacements() async {
        let failed = LiveCaptureFilters { throw Failure.startup }
        let stopped = LiveCaptureFilters {}
        stopped.cancel()
        for session in [failed, stopped] {
            let task = session.replace { Issue.record("Unexpected filter update") }
            if case .success = await task.result {
                Issue.record("Unavailable streams must not confirm an exclusion")
            }
        }
    }

    @Test func stopDuringInitialStillRejectsPendingLaser() async {
        let beganStill = Gate()
        let finishStill = Gate()
        let requested = Gate()
        let session = LiveCaptureSession { _ in Issue.record("Unexpected live frame") }
        let display = DisplayDescriptor(id: 1, frame: CGRect(x: 0, y: 0, width: 60, height: 40), scaleFactor: 2)
        let exclusions = LiveCaptureExclusions(overlay: 1, webcam: nil, laser: 2)
        let start = Task {
            try await session.start(display: display, prepareOverlay: {
                beganStill.release()
                await finishStill.wait()
                // Always stop before reaching ScreenCaptureKit, even on regression.
                #expect(Task.isCancelled)
                throw CancellationError()
            }, exclusions: { exclusions })
        }
        await beganStill.wait()
        let update = Task {
            requested.release()
            try await session.updateExcludedWindows(exclusions)
        }
        await requested.wait()
        session.stop()
        finishStill.release()
        if case .success = await start.result { Issue.record("A stopped startup completed") }
        if case .success = await update.result { Issue.record("An uninstalled filter reported success") }
    }

    @Test func stationaryScreenEdgeDoesNotResetTheTrail() {
        let lower = CGRect(x: -200, y: 0, width: 200, height: 100)
        let upper = lower.offsetBy(dx: 0, dy: 100)
        let seam = CGPoint(x: -80, y: 100)
        let next = LaserPointerController.newScreenFrame
        let unchanged = next(seam, lower) {
            Issue.record("Stationary cursor should not enumerate displays")
            return [lower, upper]
        }
        #expect(unchanged == nil)
        #expect(next(seam, upper, { [upper, lower] }) == lower)
        #expect(next(CGPoint(x: -80, y: 101), lower, { [lower, upper] }) == upper)
    }

    // An unattached NSView doesn't retain its dirty region. Observe the actual
    // invalidation requests without ordering a window onto the desktop.
    private final class TestView: LaserPointerView {
        var invalidations: [CGRect] = []

        override func setNeedsDisplay(_ invalidRect: NSRect) {
            invalidations.append(invalidRect)
        }
    }

    @Test func stationaryTrailInvalidatesOnlyAtExpiry() {
        let view = TestView(color: .red, trailLifetime: 0.5)
        view.frame = CGRect(x: 0, y: 0, width: 200, height: 100)
        let point = CGPoint(x: 80, y: 50)
        view.update(pointer: CGPoint(x: 20, y: 50), now: 1)
        view.update(pointer: point, now: 1.25)
        view.invalidations = []
        view.update(pointer: point, now: 1.49)
        #expect(view.invalidations.isEmpty)
        view.update(pointer: point, now: 1.5)
        #expect(view.invalidations.contains { $0.contains(CGPoint(x: 20, y: 50)) })
        view.invalidations = []
        view.update(pointer: point, now: 1.75)
        #expect(!view.invalidations.isEmpty)
        view.invalidations = []
        view.update(pointer: point, now: 4)
        #expect(view.invalidations.isEmpty)
        view.update(pointer: CGPoint(x: 81, y: 50), now: 4.01)
        #expect(!view.invalidations.isEmpty)
    }
}
