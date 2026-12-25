import CoreGraphics
import Foundation

/// A live filter must actually contain the requested laser window. A successful
/// update with a partial list would still feed the dot back into live zoom.
struct LiveCaptureExclusions {
    let overlay: Int?
    let webcam: Int?
    let laser: Int?

    /// A camera can be ordered while the initial window list is in flight.
    /// Refresh the display and windows together once if the list is stale.
    @MainActor
    static func resolveInitial<Display, Window>(
        _ exclusions: @MainActor () -> LiveCaptureExclusions,
        id: KeyPath<Window, CGWindowID>,
        discover: @MainActor () async throws -> (Display, [Window])
    ) async throws -> (Display, [Window]) {
        func lookup() async throws -> (Display, [Window]) {
            try Task.checkCancellation()
            let (display, windows) = try await discover()
            try Task.checkCancellation()
            return (display, try exclusions().resolve(windows, id: id))
        }
        do {
            return try await lookup()
        } catch is MissingWindow {
            return try await lookup()
        }
    }

    func resolve<Window>(
        _ windows: [Window],
        id: KeyPath<Window, CGWindowID>,
        preserving previous: Set<Int> = []
    ) throws -> [Window] {
        let requested = Set([overlay, webcam, laser].compactMap { $0 })
        let matches = windows.filter { requested.contains(Int($0[keyPath: id])) }
        // A replacement overwrites the entire filter. Never drop an existing
        // exclusion just because a fresh enumeration temporarily omitted it.
        // A non-shareable zoom window can be absent on first discovery.
        // The camera and laser are shareable and must always be found.
        var required = requested.intersection(previous)
        if let webcam { required.insert(webcam) }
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

    /// A sample queued before stop may reach the main actor after another
    /// stream has started. Only the active source can refresh the overlay.
    func acceptsFrame<Stream: AnyObject>(from source: Stream, current: Stream?) -> Bool {
        !stopped && source === current
    }

    func replace<Window>(
        _ exclusions: @escaping @MainActor () -> LiveCaptureExclusions,
        discover: @escaping @MainActor () async throws -> [Window],
        apply: @escaping @MainActor (LiveCaptureExclusions, [Window]) async throws -> Void
    ) async throws {
        try Task.checkCancellation()
        let previous = lastUpdate
        previous?.cancel()
        let task = Task {
            _ = await previous?.result
            try await startup.value
            guard !stopped else { throw CancellationError() }
            try Task.checkCancellation()
            for attempt in 1...2 {
                do {
                    let windows = try await discover()
                    try Task.checkCancellation()
                    // The overlay or camera may appear during startup or
                    // discovery. Read their IDs just before applying the filter.
                    try await apply(exclusions(), windows)
                    break
                } catch {
                    // A newly ordered transparent window may be missing from
                    // the first enumeration. Refresh once before giving up.
                    try Task.checkCancellation()
                    if attempt == 2 { throw error }
                }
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
