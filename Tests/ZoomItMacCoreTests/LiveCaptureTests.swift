import AppKit
import Testing
@testable import ZoomItMacCore

/// A one-shot rendezvous keeps these tests independent of timer resolution
/// and task scheduling. Nothing creates a real stream, window or event tap.
@MainActor
final class Gate {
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

    @Test func startupRefreshesMissingShareableWindowsOnce() async throws {
        var scans = 0
        var webcam: Int?
        let (display, excluded) = try await LiveCaptureExclusions.resolveInitial({
            LiveCaptureExclusions(overlay: 10, webcam: webcam, laser: 30)
        }, id: \CGWindowID.self) {
            scans += 1
            // The camera becomes visible after the first list was captured.
            webcam = 20
            return (scans, scans == 1 ? [10, 30] : [10, 20, 30, 40])
        }
        #expect(scans == 2 && display == 2)
        #expect(excluded == [10, 20, 30])

        scans = 0
        await #expect(throws: LiveCaptureExclusions.MissingWindow.self) {
            try await LiveCaptureExclusions.resolveInitial({
                LiveCaptureExclusions(overlay: 10, webcam: nil, laser: 30)
            }, id: \CGWindowID.self) {
                scans += 1
                return (scans, [10])
            }
        }
        #expect(scans == 2)
    }

    @Test func laserWaitsForStartupAndACompleteFilter() async {
        let start = Gate()
        let queued = Gate()
        var events: [String] = []
        var overlay: Int?
        var webcam: Int?
        let filters = LiveCaptureFilters {
            await start.wait()
            overlay = 10
            events.append("started")
        }
        var attempts = 0
        let pending = LaserPointerController.prepareWindow(30) { number in
            queued.release()
            try await filters.replace {
                LiveCaptureExclusions(overlay: overlay, webcam: webcam, laser: number)
            } discover: { () -> [CGWindowID] in
                attempts += 1
                // The laser is missing on the first lookup. The camera
                // appears during the second lookup, after startup.
                if attempts == 1 { return [10] }
                webcam = 20
                return [10, 20, 30, 40]
            } apply: { request, available in
                #expect(request.overlay == 10)
                let matched = try request.resolve(available, id: \.self)
                #expect(matched == [10, 20, 30])
                events.append("excluded")
            }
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

    @Test func incompleteReplacementMustNotDropActiveExclusions() throws {
        let existing: Set<Int> = [10, 20, 30]
        let request = LiveCaptureExclusions(overlay: 10, webcam: 20, laser: 31)
        #expect(throws: LiveCaptureExclusions.MissingWindow.self) {
            // A newly started camera may not be in the previous filter yet.
            try request.resolve([CGWindowID(10), 31], id: \.self, preserving: [10])
        }
        for partial: [CGWindowID] in [[10, 31], [20, 31], [10, 20]] {
            #expect(throws: LiveCaptureExclusions.MissingWindow.self) {
                try request.resolve(partial, id: \.self, preserving: existing)
            }
        }
        // A closed camera or superseded laser is no longer required.
        let current = LiveCaptureExclusions(overlay: 10, webcam: nil, laser: 31)
        let matched = try current.resolve([CGWindowID(10), 31], id: \.self, preserving: existing)
        #expect(matched == [10, 31])
    }

    @Test func onlyCurrentStreamCanDeliverFrames() async {
        let first = NSObject()
        let next = NSObject()
        let filters = LiveCaptureFilters {}
        await filters.waitForCompletion()
        #expect(filters.acceptsFrame(from: first, current: first))
        #expect(!filters.acceptsFrame(from: first, current: next))
        #expect(!filters.acceptsFrame(from: first, current: nil))
        filters.cancel()
        #expect(!filters.acceptsFrame(from: first, current: first))
    }

    @Test func cancelledLaserSkipsQueuedWindowLookup() async {
        let finishStartup = Gate()
        let queued = Gate()
        let filters = LiveCaptureFilters { await finishStartup.wait() }
        let pending = LaserPointerController.prepareWindow(11) { number in
            queued.release()
            try await filters.replace {
                Issue.record("A closed pointer should not request an exclusion")
                return LiveCaptureExclusions(overlay: 10, webcam: nil, laser: number)
            } discover: {
                Issue.record("Unexpected window lookup")
                return [10, 11]
            } apply: { _, _ in Issue.record("Unexpected filter replacement") }
        } reveal: {
            Issue.record("A cancelled laser became visible")
        } failed: { _ in
            Issue.record("An intentional stop should not report an error")
        }
        await queued.wait()
        pending.cancel()
        finishStartup.release()
        await pending.value
        await filters.waitForCompletion()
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
                if number == 2 { secondQueued.release() }
                try await filters.replace {
                    LiveCaptureExclusions(overlay: 10, webcam: nil, laser: number)
                } discover: { [10, number] } apply: { request, _ in
                    let laser = try #require(request.laser)
                    if laser == 1 {
                        firstInFlight.release()
                        await finishFirst.wait()
                    }
                    applied.append(laser)
                }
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

    @Test(arguments: [false, true])
    func failedFilterNeverRevealsAndDoesNotPoisonLaterRequests(_ cancelDuringUpdate: Bool) async throws {
        let filters = LiveCaptureFilters {}
        let inFlight = Gate()
        let finish = Gate()
        var lookups = 0
        var failures = 0
        var visible = false
        let failed = LaserPointerController.prepareWindow(11) { number in
            try await filters.replace {
                LiveCaptureExclusions(overlay: 10, webcam: nil, laser: number)
            } discover: {
                lookups += 1
                return [10, number]
            } apply: { _, _ in
                if cancelDuringUpdate {
                    inFlight.release()
                    await finish.wait()
                }
                throw Failure.filter
            }
        } reveal: {
            visible = true
        } failed: { error in
            #expect(error is Failure)
            failures += 1
        }
        if cancelDuringUpdate {
            await inFlight.wait()
            failed.cancel()
            finish.release()
        }
        await failed.value
        #expect(!visible)
        #expect(lookups == (cancelDuringUpdate ? 1 : 2))
        #expect(failures == (cancelDuringUpdate ? 0 : 1))
        var recovered = false
        try await filters.replace {
            LiveCaptureExclusions(overlay: 10, webcam: nil, laser: 12)
        } discover: { [10, 12] } apply: { _, _ in recovered = true }
        #expect(recovered)
    }

    @Test func failedStartupAndShutdownBlockReplacements() async {
        let failed = LiveCaptureFilters { throw Failure.startup }
        let stopped = LiveCaptureFilters {}
        stopped.cancel()
        for session in [failed, stopped] {
            await #expect(throws: (any Error).self) {
                try await session.replace {
                    LiveCaptureExclusions(overlay: 10, webcam: nil, laser: 11)
                } discover: { [10, 11] } apply: { _, _ in Issue.record("Unexpected filter update") }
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
        let completed = Gate()
        session.start(display: display, prepareOverlay: {
            beganStill.release()
            await finishStill.wait()
            // Always stop before reaching ScreenCaptureKit, even on regression.
            #expect(Task.isCancelled)
            throw CancellationError()
        }, exclusions: { exclusions }) { result in
            if case .success = result { Issue.record("A stopped startup completed") }
            completed.release()
        }
        await beganStill.wait()
        let update = Task {
            requested.release()
            try await session.updateExcludedWindows {
                Issue.record("Unexpected window lookup after stop")
                return exclusions
            }
        }
        await requested.wait()
        session.stop()
        finishStill.release()
        await completed.wait()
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
