import Foundation
import Network
import os

/// A connection to a video relay. A protocol so tests can replace the network.
protocol RelayConnection: Sendable {
    /// Connects, authenticates and returns the MPEG-TS payloads.
    func open() async throws -> AsyncThrowingStream<Data, any Error>
    /// Tells the relay to stop and closes the socket. Safe to call at any time.
    func close() async
}

/// One viewer session on a Blink relay. Use an instance only once.
actor ImmisClient: RelayConnection {
    private static let connectTimeout: Duration = .seconds(15)
    /// Lets STOP leave the machine before the socket goes away.
    private static let stopGracePeriod: Duration = .milliseconds(200)

    private let relay: RelayEndpoint
    private let connection: NWConnection
    private let trustRejected = OSAllocatedUnfairLock(initialState: false)
    private var tasks: [Task<Void, Never>] = []
    private var isAuthenticated = false
    private var isClosed = false

    init(relay: RelayEndpoint, trust: RelayTrust = .blink) {
        self.relay = relay
        let queue = DispatchQueue(label: "BlinkBar.relay")
        let host = relay.host
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(
            tls.securityProtocolOptions,
            { [trustRejected] _, secTrust, complete in
                let accepted = trust.accepts(
                    sec_trust_copy_ref(secTrust).takeRetainedValue(), host: host
                )
                if !accepted { trustRejected.withLock { $0 = true } }
                complete(accepted)
            },
            queue
        )
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: relay.port) ?? .https,
            using: NWParameters(tls: tls, tcp: tcp)
        )
        self.queue = queue
    }

    private let queue: DispatchQueue

    func open() async throws -> AsyncThrowingStream<Data, any Error> {
        try await connect()
        try Task.checkCancellation()
        guard !isClosed else { throw CancellationError() }

        // Nothing is sent before the relay's certificate has been accepted.
        send(ImmisProtocol.authHeader(for: relay))
        isAuthenticated = true

        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        tasks = [
            Task { await self.sendKeepalives() },
            Task {
                do {
                    try await self.receive(into: continuation)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            },
        ]
        return stream
    }

    func close() async {
        guard !isClosed else { return }
        isClosed = true
        tasks.first?.cancel()  // Keepalives must not follow STOP.
        if isAuthenticated, connection.state == .ready {
            send(ImmisProtocol.stop)
            try? await Task.sleep(for: Self.stopGracePeriod)
        }
        connection.cancel()  // Also ends the receive loop.
    }

    // MARK: - Socket

    private func connect() async throws {
        let (states, continuation) = AsyncStream<NWConnection.State>.makeStream()
        connection.stateUpdateHandler = { continuation.yield($0) }
        connection.start(queue: queue)
        let timeout = Task {
            try await Task.sleep(for: Self.connectTimeout)
            continuation.finish()
        }
        defer { timeout.cancel() }

        for await state in states {
            switch state {
            case .ready:
                return
            case .failed, .waiting, .cancelled:
                // "Waiting" would retry on its own; one clear failure is better.
                throw trustRejected.withLock { $0 } ? BlinkError.relayUntrusted : .network
            default:
                continue
            }
        }
        try Task.checkCancellation()
        throw BlinkError.network
    }

    private func send(_ data: Data) {
        // A failed send also ends the receive loop, which reports the error.
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    private func sendKeepalives() async {
        var tick: UInt32 = 0
        while !Task.isCancelled {
            if tick % 10 == 0 { send(ImmisProtocol.keepalive(sequence: tick / 10 + 1)) }
            send(ImmisProtocol.latencyStats)
            tick += 1
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func receive(into continuation: AsyncThrowingStream<Data, any Error>.Continuation) async throws {
        var parser = ImmisFrameParser()
        while let data = try await receiveChunk() {
            for frame in try parser.append(data) {
                switch frame.type {
                case ImmisProtocol.MessageType.close:
                    throw BlinkError.relayRejected
                case ImmisProtocol.MessageType.media where frame.payload.first == TSDemuxer.syncByte:
                    continuation.yield(frame.payload)
                default:
                    continue  // Audio setup, accessory messages and the like.
                }
            }
        }
    }

    /// Returns `nil` once the relay has closed the connection.
    private func receiveChunk() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) {
                data, _, isComplete, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if error != nil {
                    continuation.resume(throwing: BlinkError.relayClosed)
                } else {
                    continuation.resume(returning: isComplete ? nil : Data())
                }
            }
        }
    }
}
