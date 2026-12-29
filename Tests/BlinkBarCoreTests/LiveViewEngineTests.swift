import Foundation
import Testing

@testable import BlinkBarCore

/// Records what the engine asked Blink and the relay to do.
private actor FakeBlink: LiveViewService {
    enum Relay { case plays, closes, silent, rejects }

    private(set) var log: [String] = []
    private let relay: Relay
    private let startError: BlinkError?
    private let startDelay: Duration
    private let finished: Bool

    init(_ relay: Relay = .plays, startError: BlinkError? = nil, startDelay: Duration = .zero, finished: Bool = false) {
        self.relay = relay
        self.startError = startError
        self.startDelay = startDelay
        self.finished = finished
    }

    func record(_ entry: String) { log.append(entry) }
    var behaviour: Relay { relay }

    func startLiveView(_ camera: Camera) async throws -> LiveViewSession {
        log.append("start")
        try await Task.sleep(for: startDelay)
        if let startError { throw startError }
        return LiveViewSession(
            relay: RelayEndpoint(server: "immis://h/C", token: "T", cameraSerial: "S")!,
            networkID: 1, commandID: 2, pollingInterval: .milliseconds(50)
        )
    }

    func isFinished(_ session: LiveViewSession) async throws -> Bool { finished }

    func endLiveView(_ session: LiveViewSession) async -> Bool {
        log.append("end")
        return true
    }
}

private struct FakeRelay: RelayConnection {
    let blink: FakeBlink

    func open() async throws -> AsyncThrowingStream<Data, any Error> {
        await blink.record("open")
        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        switch await blink.behaviour {
        case .plays: continuation.yield(testVideo)
        case .closes: continuation.finish()
        case .silent: break
        case .rejects: continuation.finish(throwing: BlinkError.relayRejected)
        }
        return stream
    }

    func close() async { await blink.record("close") }
}

/// PAT, PMT and one tiny keyframe with a declared length.
private let testVideo: Data = {
    func packet(_ pid: Int, _ content: [UInt8]) -> [UInt8] {
        let padding = 183 - content.count
        return [0x47, 0x40 | UInt8(pid >> 8), UInt8(pid & 0xFF), 0x30, UInt8(padding), 0]
            + [UInt8](repeating: 0xFF, count: padding - 1) + content
    }
    let nals: [UInt8] = [0, 0, 1, 0x67, 1, 0, 0, 1, 0x68, 1, 0, 0, 1, 0x65, 1]
    let bytes =
        packet(0, [0, 0, 0xB0, 13, 0, 1, 0xC1, 0, 0, 0, 1, 0xE0, 0x20, 0, 0, 0, 0])
        + packet(0x20, [0, 2, 0xB0, 18, 0, 1, 0xC1, 0, 0, 0xE1, 0, 0xF0, 0, 0x1B, 0xE1, 0, 0xF0, 0, 0, 0, 0, 0])
        + packet(0x100, [0, 0, 1, 0xE0, 0, UInt8(8 + nals.count), 0x80, 0x80, 5, 0x21, 0, 1, 0, 1] + nals)
    return Data(bytes)
}()

private let camera = Camera(
    id: .init(kind: .mini, networkID: 1, cameraID: 1), name: "Test", model: "owl", isOnline: true, serial: "S"
)

private func makeEngine(_ blink: FakeBlink) -> LiveViewEngine {
    LiveViewEngine(
        service: blink,
        makeRelay: { _ in FakeRelay(blink: blink) },
        timing: .init(firstVideo: .milliseconds(200), stall: .milliseconds(300), watchdogTick: .milliseconds(10))
    )
}

/// Collects states until the engine rests, calling `stop` when `stopAt` is reached.
private func states(of engine: LiveViewEngine, stopAt: LiveViewEngine.State? = nil) async -> [LiveViewEngine.State] {
    var states: [LiveViewEngine.State] = []
    for await case .state(let state) in engine.events {
        states.append(state)
        if state == stopAt { Task { await engine.stop() } }
        if case .failed = state { break }
        if state == .idle { break }
    }
    return states
}

@Suite(.timeLimit(.minutes(1))) struct LiveViewEngineTests {
    @Test func playsAndStops() async {
        let blink = FakeBlink()
        let engine = makeEngine(blink)
        await engine.start(camera)
        #expect(await states(of: engine, stopAt: .live) == [.requesting, .connecting, .live, .stopping, .idle])
        #expect(await blink.log == ["start", "open", "close", "end"])
    }

    @Test func stoppingWhileRequestingStillEndsTheSession() async {
        let blink = FakeBlink(startDelay: .milliseconds(100))
        let engine = makeEngine(blink)
        await engine.start(camera)
        await engine.stop()
        #expect(await engine.state == .idle)
        #expect(await blink.log == ["start", "end"])
    }

    @Test func stoppingWhileConnectingEndsTheSession() async {
        let blink = FakeBlink(.silent)
        let engine = makeEngine(blink)
        await engine.start(camera)
        #expect(await states(of: engine, stopAt: .connecting) == [.requesting, .connecting, .stopping, .idle])
        #expect(await blink.log.suffix(2) == ["close", "end"])
    }

    @Test func retriesALostConnectionOnce() async {
        let blink = FakeBlink(.closes)
        let engine = makeEngine(blink)
        await engine.start(camera)
        #expect(
            await states(of: engine)
                == [.requesting, .connecting, .stopping, .requesting, .connecting, .stopping, .failed(.relayClosed)]
        )
        #expect(await blink.log == ["start", "open", "close", "end", "start", "open", "close", "end"])
    }

    @Test func doesNotRetryARejection() async {
        let blink = FakeBlink(.rejects)
        let engine = makeEngine(blink)
        await engine.start(camera)
        #expect(await states(of: engine).last == .failed(.relayRejected))
        #expect(await blink.log == ["start", "open", "close", "end"])
    }

    @Test func reportsABusyCamera() async {
        let blink = FakeBlink(startError: .cameraBusy)
        let engine = makeEngine(blink)
        await engine.start(camera)
        #expect(await states(of: engine) == [.requesting, .stopping, .failed(.cameraBusy)])
        #expect(await blink.log == ["start"])
    }

    @Test func givesUpWithoutVideo() async {
        let blink = FakeBlink(.silent)
        let engine = makeEngine(blink)
        await engine.start(camera)
        #expect(await states(of: engine).last == .failed(.noVideo))
        #expect(await blink.log == ["start", "open", "close", "end"])
    }

    @Test func stalledVideoIsNoLongerLive() async {
        let blink = FakeBlink()
        let engine = makeEngine(blink)
        await engine.start(camera)
        #expect(
            await states(of: engine)
                == [.requesting, .connecting, .live, .stopping, .failed(.relayClosed)]
        )
    }

    @Test func noticesWhenBlinkEndsTheSession() async {
        let blink = FakeBlink(finished: true)
        let engine = makeEngine(blink)
        await engine.start(camera)
        #expect(await states(of: engine).last == .failed(.sessionEnded))
        #expect(await blink.log.last == "end")
    }

    @Test func rapidTogglingLeavesNothingRunning() async {
        let blink = FakeBlink(startDelay: .milliseconds(5))
        let engine = makeEngine(blink)
        for round in 0..<10 {
            await engine.start(camera)
            try? await Task.sleep(for: .milliseconds(round * 2))
            await engine.stop()
        }
        #expect(await engine.state == .idle)
        let log = await blink.log
        #expect(log.filter { $0 == "start" }.count == 10)
        #expect(log.filter { $0 == "end" }.count == 10)
        #expect(log.filter { $0 == "open" }.count <= log.filter { $0 == "close" }.count)
    }
}
