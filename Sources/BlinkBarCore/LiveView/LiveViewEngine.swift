import Foundation

/// Runs at most one live view and makes sure it is always ended on Blink's side.
public actor LiveViewEngine {
    /// `idle -> requesting -> connecting -> live -> stopping -> idle`, plus `failed`.
    public enum State: Equatable, Sendable {
        case idle
        case requesting
        case connecting
        case live
        case stopping
        case failed(BlinkError)

        /// Every session is torn down in `stopping`, also before a failure or retry.
        func canChange(to next: State) -> Bool {
            switch (self, next) {
            case (.idle, .requesting), (.failed, .requesting), (.failed, .idle),
                (.requesting, .connecting), (.connecting, .live),
                (.requesting, .stopping), (.connecting, .stopping), (.live, .stopping),
                (.stopping, .idle), (.stopping, .failed), (.stopping, .requesting):
                true
            default:
                false
            }
        }
    }

    public enum Event: Sendable {
        case state(State)
        case video(AccessUnit)
        /// A session was closed. `confirmed` tells whether Blink says so too.
        case ended(confirmed: Bool)
    }

    struct Timing: Sendable {
        /// Battery cameras normally need 5-10 s, sometimes much longer.
        var firstVideo: Duration = .seconds(45)
        var stall: Duration = .seconds(10)
        var watchdogTick: Duration = .milliseconds(500)
    }

    public nonisolated let events: AsyncStream<Event>
    public private(set) var state = State.idle

    private let service: any LiveViewService
    private let makeRelay: @Sendable (RelayEndpoint) -> any RelayConnection
    private let timing: Timing
    private let continuation: AsyncStream<Event>.Continuation
    private var run: Task<Void, Never>?
    private var lastVideo: ContinuousClock.Instant?

    public init(api: BlinkAPI) {
        self.init(service: api, makeRelay: { ImmisClient(relay: $0) })
    }

    init(
        service: any LiveViewService,
        makeRelay: @escaping @Sendable (RelayEndpoint) -> any RelayConnection,
        timing: Timing = Timing()
    ) {
        self.service = service
        self.makeRelay = makeRelay
        self.timing = timing
        (events, continuation) = AsyncStream.makeStream()
    }

    /// Starts a live view. Does nothing while another one is active.
    public func start(_ camera: Camera) {
        guard run == nil else { return }
        change(to: .requesting)
        run = Task { await self.watch(camera) }
    }

    /// Returns once the session is closed locally and on Blink's side.
    public func stop() async {
        if let run {
            if state != .stopping { change(to: .stopping) }
            run.cancel()
            await run.value
        } else if state != .idle {
            change(to: .idle)
        }
    }

    // MARK: - Session

    private func watch(_ camera: Camera) async {
        var isRetry = false
        while true {
            let (error, wasLive) = await attempt(camera)
            if Task.isCancelled {
                run = nil
                change(to: .idle)
                return
            }
            if error.isRetryable, !wasLive, !isRetry {
                isRetry = true
                change(to: .requesting)
                continue
            }
            run = nil
            change(to: .failed(error))
            return
        }
    }

    /// Runs one session until it ends. Always leaves the engine in `stopping`.
    private func attempt(_ camera: Camera) async -> (BlinkError, wasLive: Bool) {
        lastVideo = nil
        var session: LiveViewSession?
        var relay: (any RelayConnection)?
        var failure = BlinkError.relayClosed
        do {
            // Not cancellable: if Blink opens a session, we must learn its ID to
            // be able to end it.
            let service = service
            let opened = try await Task { try await service.startLiveView(camera) }.value
            session = opened
            try Task.checkCancellation()
            change(to: .connecting)
            let connection = makeRelay(opened.relay)
            relay = connection
            try await play(opened, over: connection)
        } catch let error as BlinkError {
            failure = error
        } catch {}

        if state != .stopping { change(to: .stopping) }
        if let session {
            // A new task, because the current one may already be cancelled.
            let confirmed = await Task { [service, relay] in
                await relay?.close()
                return await service.endLiveView(session)
            }.value
            continuation.yield(.ended(confirmed: confirmed))
        }
        return (failure, lastVideo != nil)
    }

    /// Forwards video until the relay closes, the video stalls or Blink ends the
    /// session. Always throws.
    private func play(_ session: LiveViewSession, over relay: any RelayConnection) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await self.forwardVideo(from: relay) }
            group.addTask { try await self.watchForStalls() }
            group.addTask { try await self.watchCommand(session) }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private func forwardVideo(from relay: any RelayConnection) async throws {
        var demuxer = TSDemuxer()
        for try await payload in try await relay.open() {
            for unit in demuxer.append(payload) {
                try Task.checkCancellation()
                lastVideo = .now
                if state == .connecting { change(to: .live) }
                continuation.yield(.video(unit))
            }
        }
        try Task.checkCancellation()
        throw BlinkError.relayClosed
    }

    private func watchForStalls() async throws {
        let started = ContinuousClock.now
        while true {
            try await Task.sleep(for: timing.watchdogTick)
            if let lastVideo {
                if lastVideo.duration(to: .now) > timing.stall { throw BlinkError.relayClosed }
            } else if started.duration(to: .now) > timing.firstVideo {
                throw BlinkError.noVideo
            }
        }
    }

    /// Asks Blink at the interval it requested, and only during a live view.
    private func watchCommand(_ session: LiveViewSession) async throws {
        while true {
            try await Task.sleep(for: session.pollingInterval)
            // A failed check is not a reason to interrupt working video.
            if (try? await service.isFinished(session)) == true { throw BlinkError.sessionEnded }
        }
    }

    private func change(to next: State) {
        assert(state.canChange(to: next), "Illegal change from \(state) to \(next)")
        state = next
        continuation.yield(.state(next))
    }
}
