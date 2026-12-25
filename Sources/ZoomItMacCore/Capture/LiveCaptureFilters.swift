import CoreGraphics
import Foundation

/// A live filter must actually contain the requested laser window. A successful
/// update with a partial list would still feed the dot back into live zoom.
struct LiveCaptureExclusions {
    let overlay: Int?
    let webcam: Int?
    let laser: Int?

    func resolve<Window>(
        _ windows: [Window],
        id: KeyPath<Window, CGWindowID>,
        preserving previous: Set<Int> = []
    ) throws -> [Window] {
        let requested = Set([overlay, webcam, laser].compactMap { $0 })
        let matches = windows.filter { requested.contains(Int($0[keyPath: id])) }
        // A replacement overwrites the entire filter. Never drop an existing
        // exclusion just because a fresh enumeration temporarily omitted it.
        var required = requested.intersection(previous)
        if let laser { required.insert(laser) }
        guard required.isSubset(of: matches.map({ Int($0[keyPath: id]) })) else {
            throw MissingWindow()
        }
        return matches
    }

    struct MissingWindow: LocalizedError {
        var errorDescription: String? { "A ZoomIt window could not be excluded from live zoom." }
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

    func replace(
        _ exclusions: @escaping @MainActor () -> LiveCaptureExclusions,
        apply: @escaping @MainActor (LiveCaptureExclusions) async throws -> Void
    ) async throws {
        try Task.checkCancellation()
        let previous = lastUpdate
        previous?.cancel()
        let task = Task {
            _ = await previous?.result
            try await waitUntilStarted()
            try Task.checkCancellation()
            do {
                // The overlay may not have existed when the laser was toggled
                // during the initial still. Read its ID only after startup.
                try await apply(exclusions())
            } catch {
                // A newly ordered transparent window may be missing from the
                // first enumeration. Refresh once before refusing to show it.
                try Task.checkCancellation()
                try await apply(exclusions())
            }
            try Task.checkCancellation()
        }
        lastUpdate = task
        // Turning the laser off cancels the caller even when there is no
        // subsequent toggle to supersede this unstructured task.
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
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
