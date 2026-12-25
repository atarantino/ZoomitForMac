import CoreGraphics
import Foundation

/// A live filter must actually contain the requested laser window. A successful
/// update with a partial list would still feed the dot back into live zoom.
struct LiveCaptureExclusions {
    let overlay: Int?
    let webcam: Int?
    let laser: Int?

    func resolve<Window>(_ windows: [Window], id: KeyPath<Window, CGWindowID>) throws -> [Window] {
        let requested = Set([overlay, webcam, laser].compactMap { $0 })
        let matches = windows.filter { requested.contains(Int($0[keyPath: id])) }
        if let laser, !matches.contains(where: { Int($0[keyPath: id]) == laser }) {
            throw MissingLaserWindow()
        }
        return matches
    }

    struct MissingLaserWindow: LocalizedError {
        var errorDescription: String? { "The laser pointer could not be excluded from live zoom." }
    }
}

/// Main-actor isolation alone doesn't order asynchronous ScreenCaptureKit
/// calls. Serialize filter replacements behind startup and each other, even
/// when an older request is superseded while its update is in flight.
@MainActor
final class LiveCaptureFilters {
    private let startup: Task<Void, Error>
    private var lastUpdate: Task<Void, Error>?
    private var stopped = false

    init(start: @escaping @MainActor () async throws -> Void) {
        startup = Task { try await start() }
    }

    func waitUntilStarted() async throws {
        try await startup.value
        guard !stopped else { throw CancellationError() }
    }

    func replace(_ update: @escaping @MainActor () async throws -> Void) -> Task<Void, Error> {
        let previous = lastUpdate
        previous?.cancel()
        let task = Task {
            _ = await previous?.result
            try await waitUntilStarted()
            try Task.checkCancellation()
            do {
                try await update()
            } catch {
                // A newly ordered transparent window may be missing from the
                // first enumeration. Refresh once before refusing to show it.
                try Task.checkCancellation()
                try await update()
            }
            try Task.checkCancellation()
        }
        lastUpdate = task
        return task
    }

    func cancel() {
        stopped = true
        startup.cancel()
        lastUpdate?.cancel()
    }

    func waitForCompletion() async {
        _ = await startup.result
        _ = await lastUpdate?.result
    }
}
