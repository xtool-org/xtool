import XCLIUtils
import XUtils
import Foundation
import ConcurrencyExtras
import Dependencies
import NIOCore

typealias ProjserverClientConnection = ProjserverConnection<ProjserverResponsePacket, ProjserverRequestPacket>
typealias ProjserverServerConnection = ProjserverConnection<ProjserverRequestPacket, ProjserverResponsePacket>

struct ProjserverConnection<Inbound: Decodable & Sendable, Outbound: Encodable & Sendable>: Sendable {
    private let commandID = LockIsolated(0)
    let channel: any Channel
    let packets: AsyncThrowingStream<Inbound, any Error>

    static func install(on channel: any Channel) -> EventLoopFuture<Self> {
        let (packets, continuation) = AsyncThrowingStream.makeStream(of: Inbound.self)
        let connection = Self(channel: channel, packets: packets)
        return channel.eventLoop.submit {
            try channel.pipeline.syncOperations.addHandlers(
                ByteToMessageHandler(ProjserverPacketDecoder<Inbound>()),
                MessageToByteHandler(ProjserverPacketEncoder<Outbound>()),
                Receiver(continuation: continuation)
            )
            return connection
        }
    }

    @discardableResult
    func send(_ packet: Outbound) -> EventLoopFuture<Void> {
        channel.writeAndFlush(packet)
    }

    /// Sends a packet and waits for it to be written, even if this task is cancelled.
    ///
    /// The peer might have stopped reading (e.g. it's suspended), so this gives up waiting after
    /// `timeout`. The packet stays queued until the connection closes.
    func send(_ packet: Outbound, waitingUpTo timeout: Duration) async {
        let written = channel.eventLoop.makePromise(of: Void.self)
        let timer = channel.eventLoop.scheduleTask(in: TimeAmount(timeout)) { written.succeed(()) }
        send(packet).whenComplete { _ in
            timer.cancel()
            written.succeed(())
        }
        try? await written.futureResult.get()
    }

    /// Cancellation stops waiting for a write, leaving queued packets ordered on the socket.
    func sendCancellable(_ packet: Outbound) async throws {
        try Task.checkCancellation()
        let (completed, continuation) = AsyncThrowingStream.makeStream(of: Void.self)
        send(packet).whenComplete { result in
            switch result {
            case .success:
                continuation.yield(())
                continuation.finish()
            case .failure(let error):
                continuation.finish(throwing: error)
            }
        }
        var iterator = completed.makeAsyncIterator()
        _ = try await iterator.next()
        try Task.checkCancellation()
    }

    func close() {
        channel.close(promise: nil)
    }

    private final class Receiver: ChannelInboundHandler, Sendable {
        typealias InboundIn = Inbound

        let continuation: AsyncThrowingStream<Inbound, any Error>.Continuation

        init(continuation: AsyncThrowingStream<Inbound, any Error>.Continuation) {
            self.continuation = continuation
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            continuation.yield(unwrapInboundIn(data))
        }

        func channelInactive(context: ChannelHandlerContext) {
            continuation.finish()
        }

        func errorCaught(context: ChannelHandlerContext, error: any Error) {
            continuation.finish(throwing: error)
            context.close(promise: nil)
        }
    }
}

extension ProjserverConnection where Outbound == ProjserverRequestPacket {
    /// IDs increase from one, shared by all copies of this connection.
    func nextCommandID() -> Int {
        commandID.withValue {
            $0 += 1
            return $0
        }
    }
}

extension Error {
    /// Whether this error from a ``ProjserverConnection`` means that its peer disconnected.
    var isProjserverDisconnection: Bool {
        switch self {
        case let error as IOError: [ECONNRESET, EPIPE].contains(error.errnoCode)
        case let error as ChannelError: [.ioOnClosedChannel, .alreadyClosed].contains(error)
        default: false
        }
    }
}

// Tests run in parallel, and can be starved of CPU time or threads for seconds at a time, so timeouts
// are longer in tests. Tests for the timeouts themselves override them.

private enum ProjserverConnectTimeoutKey: DependencyKey {
    static let liveValue = Duration.seconds(1)
    static let testValue = Duration.seconds(30)
}

private enum ProjserverHandshakeTimeoutKey: DependencyKey {
    static let liveValue = Duration.seconds(2)
    static let testValue = Duration.seconds(30)
}

private enum ProjserverFlushTimeoutKey: DependencyKey {
    static let liveValue = Duration.seconds(2)
    static let testValue = Duration.seconds(30)
}

extension DependencyValues {
    /// How long a finished command waits for its client to read its result.
    var projserverFlushTimeout: Duration {
        get { self[ProjserverFlushTimeoutKey.self] }
        set { self[ProjserverFlushTimeoutKey.self] = newValue }
    }

    /// How long a client waits for its connection to the server to open.
    var projserverConnectTimeout: Duration {
        get { self[ProjserverConnectTimeoutKey.self] }
        set { self[ProjserverConnectTimeoutKey.self] = newValue }
    }

    /// How long each side of a new connection waits for the other's next handshake packet.
    var projserverHandshakeTimeout: Duration {
        get { self[ProjserverHandshakeTimeoutKey.self] }
        set { self[ProjserverHandshakeTimeoutKey.self] = newValue }
    }
}

private let maximumPacketSize = 16 * 1024 * 1024

struct ProjserverPacketDecoder<Packet: Decodable & Sendable>: ByteToMessageDecoder {
    typealias InboundOut = Packet

    func decode(context: ChannelHandlerContext, buffer: inout ByteBuffer) throws -> DecodingState {
        guard let length = buffer.getInteger(at: buffer.readerIndex, as: UInt32.self) else { return .needMoreData }
        guard length > 0, length <= maximumPacketSize else {
            throw Console.Error("Invalid project server packet length: \(length)")
        }
        let count = Int(length)
        guard buffer.readableBytes >= 4 + count else { return .needMoreData }
        let payload = Data(buffer.readableBytesView.dropFirst(4).prefix(count))
        let packet = try JSONDecoder().decode(Packet.self, from: payload)
        buffer.moveReaderIndex(forwardBy: 4 + count)
        context.fireChannelRead(wrapInboundOut(packet))
        return .continue
    }

    func decodeLast(context: ChannelHandlerContext, buffer: inout ByteBuffer, seenEOF: Bool) throws -> DecodingState {
        let state = try decode(context: context, buffer: &buffer)
        if seenEOF, state == .needMoreData, buffer.readableBytes > 0 {
            throw Console.Error("Truncated project server packet")
        }
        return state
    }
}

struct ProjserverPacketEncoder<Packet: Encodable & Sendable>: MessageToByteEncoder {
    typealias OutboundIn = Packet

    func encode(data: Packet, out: inout ByteBuffer) throws {
        let payload = try JSONEncoder().encode(data)
        guard payload.count <= maximumPacketSize else {
            throw Console.Error("Project server packet is too large")
        }
        out.writeInteger(UInt32(payload.count))
        out.writeBytes(payload)
    }
}
