import AppKit
import Testing
@testable import ZoomItMacCore

/// Exercise the real hotkey path without querying the desktop or permissions.
private struct TestDesktop: SettingsStore, DisplayManager, PermissionService {
    func load() -> AppSettings { .defaults }
    func save(_ settings: AppSettings) { Issue.record("Unexpected settings write") }
    func displays() -> [DisplayDescriptor] {
        [DisplayDescriptor(id: 1, frame: CGRect(x: 0, y: 0, width: 60, height: 40), scaleFactor: 2)]
    }
    func activeDisplay() -> DisplayDescriptor? { displays().first }
    func currentState() -> PermissionState { PermissionState(screenCapture: PermissionStatus(isGranted: true)) }
    func requestScreenCaptureAccess() -> Bool {
        Issue.record("Unexpected screen permission request")
        return false
    }
    func openSystemSettings() { Issue.record("Unexpected system settings") }
    func microphoneStatus() -> MicrophonePermission { .denied }
    func speechRecognitionStatus() -> SpeechRecognitionPermission { .denied }
    func cameraStatus() -> MicrophonePermission { .denied }
    func requestMicrophoneAccess(completion: (@MainActor @Sendable () -> Void)?) { Issue.record("Unexpected microphone") }
    func requestSpeechRecognitionAccess(completion: (@MainActor @Sendable () -> Void)?) {
        Issue.record("Unexpected speech recognition request")
    }
    func requestCameraAccess(completion: (@MainActor @Sendable () -> Void)?) { Issue.record("Unexpected camera") }
    func openMicrophoneSettings() { Issue.record("Unexpected microphone settings") }
    func openSpeechRecognitionSettings() { Issue.record("Unexpected speech recognition settings") }
    func openCameraSettings() { Issue.record("Unexpected camera settings") }
}

@MainActor
private final class SuspendedStill: ScreenCaptureService {
    let began = Gate()
    let finish = Gate()
    let returned = Gate()
    var cancelled = false
    var error: Error = CancellationError()

    func captureDisplay(_ display: DisplayDescriptor, excludingWindowNumbers: [Int]) async throws -> CapturedFrame {
        began.release()
        await finish.wait()
        cancelled = Task.isCancelled
        returned.release()
        // Never allow a real overlay or stream, even if cancellation regresses.
        throw error
    }
}

@MainActor
struct LiveZoomCoordinatorTests {
    private enum Failure: Error { case startup, filter }

    private func makeCoordinator(still: SuspendedStill) -> ModeCoordinator {
        let desktop = TestDesktop()
        let resources = UserDefaultsUserSelectedResourceAccess()
        return ModeCoordinator(
            settingsStore: desktop, permissionService: desktop, displayManager: desktop,
            captureService: still,
            overlayController: OverlayWindowController(
                userSelectedResourceAccess: resources, settingsStore: desktop, permissionService: desktop
            ),
            annotationController: AnnotationController(), viewportController: ZoomViewportController(),
            userSelectedResourceAccess: resources
        )
    }

    @Test(arguments: [AppCommand.activateLiveZoom, .exit])
    func stopWhileWaitingForFirstStill(_ command: AppCommand) async {
        let still = SuspendedStill()
        let coordinator = makeCoordinator(still: still)
        coordinator.presentError = { _ in Issue.record("Unexpected alert after cancellation") }
        coordinator.onBeginLiveZoomNavigation = { Issue.record("A cancelled session enabled navigation") }
        coordinator.handle(.activateLiveZoom)
        await still.began.wait()
        coordinator.handle(command)
        still.finish.release()
        await still.returned.wait()
        #expect(still.cancelled)
        #expect(coordinator.mode == .idle)
    }

    @Test func startupErrorWaitsForPendingLaserBeforePresentingAlert() async {
        let still = SuspendedStill()
        still.error = Failure.startup
        let coordinator = makeCoordinator(still: still)
        let laser = coordinator.laserPointerController
        let preparing = Gate()
        let presented = Gate()
        var events: [String] = []
        coordinator.onEndLiveZoomNavigation = { events.append("closed") }
        coordinator.presentError = { error in
            #expect(error as? Failure == .startup)
            #expect(!laser.shouldHandleEscape())
            events.append("alert")
            presented.release()
        }
        coordinator.handle(.activateLiveZoom)
        await still.began.wait()
        let prepare = laser.prepareToShow
        laser.prepareToShow = { number in
            preparing.release()
            try await prepare(number)
        }
        laser.prepareForDisplay(42) {
            events.append("desktop")
        } failed: { _ in
            Issue.record("A failed live zoom should leave the desktop laser available")
        }
        await preparing.wait()
        still.finish.release()
        await presented.wait()
        #expect(events == ["closed", "desktop", "alert"])
        #expect(coordinator.mode == .idle)
        #expect(laser.shouldHandleEscape())
    }

    @Test func failureClearsSessionBeforeReleasingPendingLaser() async throws {
        let beganUpdate = Gate()
        let session = LiveCaptureSession { _ in Issue.record("Unexpected frame") }
        var current: LiveCaptureSession? = session
        var events: [String] = []
        let request = LiveCaptureExclusions(overlay: nil, webcam: nil, laser: 42)
        let display = try #require(TestDesktop().activeDisplay())
        session.start(display: display, prepareOverlay: {
            await beganUpdate.wait()
            throw Failure.startup
        }, exclusions: { request }) { result in
            if case .success = result { Issue.record("Expected a failed startup") }
            current = nil
            session.stop()
            events.append("closed")
        }

        try await ModeCoordinator.prepareLaserWindow(currentSession: { current }) { active in
            beganUpdate.release()
            try await active.updateExcludedWindows { request }
        }
        events.append("desktop")
        #expect(events == ["closed", "desktop"])
    }

    @Test(arguments: [true, false])
    func replacementSessionMustConfirmItsOwnExclusion(_ oldFailed: Bool) async throws {
        let first = LiveCaptureSession { _ in Issue.record("Unexpected old frame") }
        let next = LiveCaptureSession { _ in Issue.record("Unexpected new frame") }
        var current = first
        var attempts: [LiveCaptureSession] = []
        try await ModeCoordinator.prepareLaserWindow(currentSession: { current }) { active in
            attempts.append(active)
            if active === first {
                current = next
                if oldFailed { throw Failure.filter }
            }
        }
        #expect(attempts == [first, next])
        await #expect(throws: Failure.filter) {
            try await ModeCoordinator.prepareLaserWindow(currentSession: { current }) { _ in
                throw Failure.filter
            }
        }
    }
}
