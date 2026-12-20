//
//  AsyncHTTPClient+HTTP.swift
//
//
//  Created by Kabir Oberai on 05/05/21.
//

#if os(Linux)
import Foundation
import AsyncHTTPClient
import NIO
import NIOHTTP1
import NIOSSL
import NIOFoundationCompat
import NIOWebSocket
import ConcurrencyExtras
import WebSocketKit
import OpenAPIRuntime
import OpenAPIAsyncHTTPClient
import Dependencies

extension HTTPClientDependencyKey: DependencyKey {
    public static let liveValue: HTTPClientProtocol = Client()
}

private struct Client: HTTPClientProtocol {
    private static var proxyConfiguration: HTTPClient.Configuration.Proxy? {
        // e.g. `XTL_HTTP_PROXY=localhost:8080`
        guard let value = ProcessInfo.processInfo.environment["XTL_HTTP_PROXY"],
              let separator = value.lastIndex(of: ":"),
              let port = Int(value[value.index(after: separator)...]) else {
            return nil
        }

        let host = String(value[..<separator])
        return host.isEmpty ? nil : .server(host: host, port: port)
    }

    private static let tlsConfiguration: TLSConfiguration = {
        let appleRoots = appleRootCertificates.map { pem in
            // if ssl cert parsing fails we're screwed so we might as well force try
            // swiftlint:disable:next force_try
            try! NIOSSLCertificate(bytes: Array(pem.utf8), format: .pem)
        }
        var tlsConfiguration: TLSConfiguration = .makeClientConfiguration()
        tlsConfiguration.additionalTrustRoots = [.certificates(appleRoots)]
        if ProcessInfo.processInfo.environment["XTL_DISABLE_TLS_VALIDATION"] == "1" {
            tlsConfiguration.certificateVerification = .none
        }
        return tlsConfiguration
    }()

    var client: HTTPClient

    init(restrictRedirectsToOrigin: Bool = false) {
        var config = HTTPClient.Configuration(
            tlsConfiguration: Self.tlsConfiguration,
            proxy: Self.proxyConfiguration,
            decompression: .enabled(limit: .none)
        )
        config.timeout.connect = .seconds(60)
        // Bound each read as well as the connect: a server
        // that accepts the connection but never responds
        // must throw so anisette fallback can advance to
        // the next issuer instead of stalling forever.
        // AsyncHTTPClient's default is no read timeout.
        config.timeout.read = .seconds(30)
        if restrictRedirectsToOrigin {
            // Never resend a bound request body to another origin.
            config.redirectConfiguration = .disallow
        }
        self.client = HTTPClient(configuration: config)
    }

    func makeWebSocket(url: URL) async throws -> any WebSocketSession {
        // Own the channel instead of using WebSocketKit's
        // connect: that waits for the upgrade promise with
        // no deadline, and NIO's get() ignores task
        // cancellation, so an issuer that accepts the
        // connection but never completes the upgrade would
        // stall fallback forever. Here the whole connect +
        // upgrade is bounded, and timeout or cancellation
        // closes the channel and settles the wait. The
        // receive deadline in the session wrapper still
        // bounds a connected-but-silent peer afterwards.
        guard let scheme = url.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss",
              let host = url.host
        else { throw Errors.connectFailed }
        let port = url.port ?? (scheme == "wss" ? 443 : 80)
        let eventLoop = client.eventLoopGroup.next()
        let waiter = WebSocketUpgradeWaiter(
            promise: eventLoop.makePromise(
                of: WebSocketSessionWrapper.self
            )
        )
        let deadline = eventLoop.scheduleTask(in: .seconds(30)) {
            waiter.fail(URLError(.timedOut))
        }
        waiter.setDeadline(deadline)

        let hostHeader = host.contains(":") ? "[\(host)]" : host
        let hostValue = url.port.map { "\(hostHeader):\($0)" }
            ?? hostHeader
        // The request target carries the path as encoded:
        // `url.path` decodes percent escapes, which would
        // send a different path than the URL names.
        let encodedPath = url.path(percentEncoded: true)
        let uri = (encodedPath.isEmpty ? "/" : encodedPath)
            + (url.query.map { "?\($0)" } ?? "")
        let bootstrap = ClientBootstrap(group: eventLoop)
            .channelOption(
                ChannelOptions.socket(
                    SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY
                ),
                value: 1
            )
            .channelOption(
                ChannelOptions.connectTimeout, value: .seconds(30)
            )
            .channelInitializer { channel in
                // One handler per channel: a handler carries
                // per-connection state and belongs to one
                // pipeline, so an attempt that loses the
                // race must not share it with the winner.
                // The waiter settles once and ignores losing
                // attempts.
                let upgradeHandler = WebSocketUpgradeRequestHandler(
                    host: hostValue, uri: uri, waiter: waiter,
                    channelID: ObjectIdentifier(channel as AnyObject)
                )
                // Subscribe to onText/onBinary in the same
                // event-loop tick the WebSocket is created,
                // inside the wrapper's initializer.
                let upgrader = NIOWebSocketClientUpgrader(
                    maxFrameSize: 1 << 14,
                    automaticErrorHandling: true,
                    upgradePipelineHandler: { channel, _ in
                        WebSocket.client(on: channel) { webSocket in
                            waiter.succeed(
                                WebSocketSessionWrapper(
                                    webSocket: webSocket,
                                    channel: channel
                                )
                            )
                        }
                    }
                )
                let config: NIOHTTPClientUpgradeConfiguration = (
                    upgraders: [upgrader],
                    completionHandler: { context in
                        context.pipeline.removeHandler(
                            upgradeHandler, promise: nil
                        )
                    }
                )
                do {
                    if scheme == "wss" {
                        let tlsHandler: NIOSSLClientHandler
                        do {
                            tlsHandler = try NIOSSLClientHandler(
                                context: NIOSSLContext(
                                    configuration: Self.tlsConfiguration
                                ),
                                serverHostname: host
                            )
                        } catch let error as NIOSSLExtraError
                            where error == .cannotUseIPAddressInSNI {
                            tlsHandler = try NIOSSLClientHandler(
                                context: NIOSSLContext(
                                    configuration: Self.tlsConfiguration
                                ),
                                serverHostname: nil
                            )
                        }
                        try channel.pipeline.syncOperations
                            .addHandler(tlsHandler)
                    }
                    try channel.pipeline.syncOperations
                        .addHTTPClientHandlers(
                            leftOverBytesStrategy: .forwardBytes,
                            withClientUpgrade: config
                        )
                    try channel.pipeline.syncOperations
                        .addHandler(upgradeHandler)
                    return channel.eventLoop
                        .makeSucceededVoidFuture()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }
        bootstrap.connect(host: host, port: port)
            .whenComplete { result in
                switch result {
                case .success(let channel):
                    waiter.setChannel(channel)
                case .failure(let error):
                    waiter.fail(error)
                }
            }
        return try await withTaskCancellationHandler {
            try await waiter.promise.futureResult.get()
        } onCancel: {
            waiter.fail(CancellationError())
        }
    }

    private enum Errors: Error {
        case connectFailed
    }

    var asOpenAPITransport: any ClientTransport {
        AsyncHTTPClientTransport(configuration: .init(client: client))
    }

    func withEphemeralClient<T>(
        perform: (any HTTPClientProtocol) async throws -> T
    ) async throws -> T {
        let ephemeralClient = Client()
        let result = await Result { try await perform(ephemeralClient) }
        try? await ephemeralClient.client.shutdown()
        return try result.get()
    }

    func withRedirectRestrictedClient<T>(
        perform: (any HTTPClientProtocol) async throws -> T
    ) async throws -> T {
        let restrictedClient = Client(restrictRedirectsToOrigin: true)
        let result = await Result { try await perform(restrictedClient) }
        try? await restrictedClient.client.shutdown()
        return try result.get()
    }
}

/// Settles a pending connect + upgrade exactly once.
/// Timeout, cancellation, connect failure, a rejected
/// upgrade and a successful upgrade race here; the first
/// outcome wins, and a failure outcome closes the channel
/// (when it exists yet — a channel that arrives after the
/// wait already settled is closed on arrival).
private final class WebSocketUpgradeWaiter: @unchecked Sendable {
    let promise: EventLoopPromise<WebSocketSessionWrapper>
    private let state = LockIsolated((
        // nil while pending; otherwise whether success
        // settled the wait, which decides a late channel's
        // fate in setChannel.
        settledSuccessfully: Optional<Bool>.none,
        channel: Optional<any Channel>.none,
        deadline: Optional<Scheduled<Void>>.none,
        // Failures from channels before connect selected
        // one, per channel, held until selection says
        // which channel was the winner: a losing attempt
        // failing first must not displace the selected
        // channel's own failure.
        pendingFailures: [ObjectIdentifier: Error]()
    ))

    init(promise: EventLoopPromise<WebSocketSessionWrapper>) {
        self.promise = promise
    }

    func setDeadline(_ deadline: Scheduled<Void>) {
        let alreadySettled = state.withValue { state -> Bool in
            state.deadline = deadline
            return state.settledSuccessfully != nil
        }
        if alreadySettled { deadline.cancel() }
    }

    func setChannel(_ channel: any Channel) {
        let (settledSuccessfully, pendingFailure) = state.withValue {
            state -> (Bool?, Error?) in
            state.channel = channel
            let pending = state.pendingFailures[
                ObjectIdentifier(channel as AnyObject)
            ]
            state.pendingFailures = [:]
            return (state.settledSuccessfully, pending)
        }
        // A channel arriving after timeout or cancellation
        // settled the wait is closed on arrival; one
        // arriving after success is the session's own
        // channel and stays open.
        if settledSuccessfully == false {
            channel.close(promise: nil)
        } else if settledSuccessfully == nil,
                  let pendingFailure {
            // The selected channel already failed before
            // selection was registered: settle with that
            // failure instead of waiting for the deadline.
            fail(pendingFailure)
        }
    }

    /// Failure reported by one attempt's handler. Only
    /// the channel connect selected may settle the wait:
    /// a losing attempt closing or erroring must not fail
    /// the winner's upgrade.
    func fail(_ error: Error, from channelID: ObjectIdentifier) {
        let isSelected = state.withValue { state -> Bool in
            if let channel = state.channel {
                return ObjectIdentifier(channel as AnyObject)
                    == channelID
            }
            if state.pendingFailures[channelID] == nil {
                state.pendingFailures[channelID] = error
            }
            return false
        }
        if isSelected { fail(error) }
    }

    func succeed(_ wrapper: WebSocketSessionWrapper) {
        guard claim(successfully: true) else {
            // Timed out or cancelled while upgrading: do not
            // hand out a session nobody is waiting for.
            wrapper.close()
            return
        }
        promise.succeed(wrapper)
    }

    func fail(_ error: Error) {
        guard claim(successfully: false) else { return }
        let channel = state.value.channel
        channel?.close(promise: nil)
        promise.fail(error)
    }

    private func claim(successfully: Bool) -> Bool {
        let (claimed, deadline) = state.withValue {
            state -> (Bool, Scheduled<Void>?) in
            if state.settledSuccessfully != nil {
                return (false, nil)
            }
            state.settledSuccessfully = successfully
            return (true, state.deadline)
        }
        deadline?.cancel()
        return claimed
    }
}

/// Sends the upgrade request and reports any HTTP response
/// that reaches it: the upgrade handler consumes a
/// successful 101, so a response here is a rejection.
/// Channel closure or error before the upgrade also settles
/// the wait instead of leaving it pending.
private final class WebSocketUpgradeRequestHandler:
    ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable
{
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart

    private let host: String
    private let uri: String
    private let waiter: WebSocketUpgradeWaiter
    private let channelID: ObjectIdentifier
    private var requestSent = false

    init(
        host: String, uri: String,
        waiter: WebSocketUpgradeWaiter,
        channelID: ObjectIdentifier
    ) {
        self.host = host
        self.uri = uri
        self.waiter = waiter
        self.channelID = channelID
    }

    func handlerAdded(context: ChannelHandlerContext) {
        if context.channel.isActive {
            sendRequest(context: context)
        }
    }

    func channelActive(context: ChannelHandlerContext) {
        sendRequest(context: context)
        context.fireChannelActive()
    }

    private func sendRequest(context: ChannelHandlerContext) {
        guard !requestSent else { return }
        requestSent = true
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: host)
        let head = HTTPRequestHead(
            version: .http1_1, method: .GET, uri: uri, headers: headers
        )
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        let empty = context.channel.allocator.buffer(capacity: 0)
        context.write(
            wrapOutboundOut(.body(.byteBuffer(empty))), promise: nil
        )
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if case .head(let responseHead) = unwrapInboundIn(data) {
            waiter.fail(
                WebSocketClient.Error.invalidResponseStatus(
                    responseHead
                ),
                from: channelID
            )
            context.close(promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        waiter.fail(URLError(.networkConnectionLost), from: channelID)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        waiter.fail(error, from: channelID)
        context.close(promise: nil)
    }
}

private final class WebSocketSessionWrapper: WebSocketSession {
    let webSocket: WebSocket
    let channel: any Channel
    let stream: AsyncStream<WebSocketMessage>
    private let finishStream: @Sendable () -> Void

    init(webSocket: WebSocket, channel: any Channel) {
        self.webSocket = webSocket
        self.channel = channel

        let (stream, continuation) = AsyncStream<WebSocketMessage>.makeStream(bufferingPolicy: .unbounded)
        self.stream = stream
        self.finishStream = { continuation.finish() }
        webSocket.onText { _, text in
            continuation.yield(.text(text))
        }
        webSocket.onBinary { _, data in
            continuation.yield(.data(Data(data.readableBytesView)))
        }
        // Peer closure must settle pending receives: without
        // this, a server that closes mid-provisioning leaves
        // the receive waiting until the deadline below, and
        // issuer fallback cannot proceed promptly. Buffered
        // messages are still delivered before the stream ends.
        webSocket.onClose.whenComplete { _ in
            continuation.finish()
        }
    }

    deinit {
        close()
    }

    func close() {
        finishStream()
        Task { [webSocket] in try? await webSocket.close() }
    }

    func send(_ message: WebSocketMessage) async throws {
        switch message {
        case .text(let text):
            try await webSocket.send(text)
        case .data(let data):
            try await webSocket.send(.init(data))
        }
    }

    func receive() async throws -> WebSocketMessage {
        // A closed connection surfaces as a transport error
        // as soon as the stream ends; the deadline only
        // bounds a connected-but-silent peer, and is not
        // relied on to detect closure.
        let stream = stream
        let channel = channel
        // The timer only reports its outcome; the parent
        // closes the channel only when the timeout is the
        // outcome selected, so a timer that fired just as
        // a message arrived cannot close the socket under
        // the successful receive.
        enum Outcome: Sendable {
            case message(WebSocketMessage)
            case timedOut
        }
        let outcome = try await withThrowingTaskGroup(
            of: Outcome.self
        ) { group in
            group.addTask {
                guard let message = await stream.first(where: { _ in true })
                else { throw URLError(.networkConnectionLost) }
                return .message(message)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(30))
                return .timedOut
            }
            defer { group.cancelAll() }
            let outcome = try await group.next()!
            if case .timedOut = outcome {
                // Force-close the channel: a peer silent
                // past the deadline cannot be relied on to
                // acknowledge a graceful WebSocket close,
                // and closing here also settles the message
                // child before the group waits for it.
                // Normal completion still closes gracefully.
                channel.close(promise: nil)
            }
            return outcome
        }
        switch outcome {
        case .message(let message):
            return message
        case .timedOut:
            throw URLError(.timedOut)
        }
    }
}

// MARK: - Apple Root Certificates

// https://www.apple.com/certificateauthority/

private let appleRootCertificates: [String] = [
    appleRootPEM,
    appleRootG2PEM,
    appleRootG3PEM,
]

// https://www.apple.com/appleca/AppleIncRootCertificate.cer
private let appleRootPEM = """
-----BEGIN CERTIFICATE-----
MIIEuzCCA6OgAwIBAgIBAjANBgkqhkiG9w0BAQUFADBiMQswCQYDVQQGEwJVUzET
MBEGA1UEChMKQXBwbGUgSW5jLjEmMCQGA1UECxMdQXBwbGUgQ2VydGlmaWNhdGlv
biBBdXRob3JpdHkxFjAUBgNVBAMTDUFwcGxlIFJvb3QgQ0EwHhcNMDYwNDI1MjE0
MDM2WhcNMzUwMjA5MjE0MDM2WjBiMQswCQYDVQQGEwJVUzETMBEGA1UEChMKQXBw
bGUgSW5jLjEmMCQGA1UECxMdQXBwbGUgQ2VydGlmaWNhdGlvbiBBdXRob3JpdHkx
FjAUBgNVBAMTDUFwcGxlIFJvb3QgQ0EwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAw
ggEKAoIBAQDkkakJH5HbHkdQ6wXtXnmELes2oldMVeyLGYne+Uts9QerIjAC6Bg+
+FAJ039BqJj50cpmnCRrEdCju+QbKsMflZ56DKRHi1vUFjczy8QPTc4UadHJGXL1
XQ7Vf1+b8iUDulWPTV0N8WQ1IxVLFVkds5T39pyez1C6wVhQZ48ItCD3y6wsIG9w
tj8BMIy3Q88PnT3zK0koGsj+zrW5DtleHNbLPbU6rfQPDgCSC7EhFi501TwN22IW
q6NxkkdTVcGvL0Gz+PvjcM3mo0xFfh9Ma1CWQYnEdGILEINBhzOKgbEwWOxaBDKM
aLOPHd5lc/9nXmW8Sdh2nzMUZaF3lMktAgMBAAGjggF6MIIBdjAOBgNVHQ8BAf8E
BAMCAQYwDwYDVR0TAQH/BAUwAwEB/zAdBgNVHQ4EFgQUK9BpR5R2Cf70a40uQKb3
R01/CF4wHwYDVR0jBBgwFoAUK9BpR5R2Cf70a40uQKb3R01/CF4wggERBgNVHSAE
ggEIMIIBBDCCAQAGCSqGSIb3Y2QFATCB8jAqBggrBgEFBQcCARYeaHR0cHM6Ly93
d3cuYXBwbGUuY29tL2FwcGxlY2EvMIHDBggrBgEFBQcCAjCBthqBs1JlbGlhbmNl
IG9uIHRoaXMgY2VydGlmaWNhdGUgYnkgYW55IHBhcnR5IGFzc3VtZXMgYWNjZXB0
YW5jZSBvZiB0aGUgdGhlbiBhcHBsaWNhYmxlIHN0YW5kYXJkIHRlcm1zIGFuZCBj
b25kaXRpb25zIG9mIHVzZSwgY2VydGlmaWNhdGUgcG9saWN5IGFuZCBjZXJ0aWZp
Y2F0aW9uIHByYWN0aWNlIHN0YXRlbWVudHMuMA0GCSqGSIb3DQEBBQUAA4IBAQBc
NplMLXi37Yyb3PN3m/J20ncwT8EfhYOFG5k9RzfyqZtAjizUsZAS2L70c5vu0mQP
y3lPNNiiPvl4/2vIB+x9OYOLUyDTOMSxv5pPCmv/K/xZpwUJfBdAVhEedNO3iyM7
R6PVbyTi69G3cN8PReEnyvFteO3ntRcXqNx+IjXKJdXZD9Zr1KIkIxH3oayPc4Fg
xhtbCS+SsvhESPBgOJ4V9T0mZyCKM2r3DYLP3uujL/lTaltkwGMzd/c6ByxW69oP
IQ7aunMZT7XZNn/Bh1XZp5m5MkL72NVxnn6hUrcbvZNCJBIqxw8dtk2cXmPIS4AX
UKqK1drk/NAJBzewdXUh
-----END CERTIFICATE-----
"""

// https://www.apple.com/certificateauthority/AppleRootCA-G2.cer
private let appleRootG2PEM = """
-----BEGIN CERTIFICATE-----
MIIFkjCCA3qgAwIBAgIIAeDltYNno+AwDQYJKoZIhvcNAQEMBQAwZzEbMBkGA1UE
AwwSQXBwbGUgUm9vdCBDQSAtIEcyMSYwJAYDVQQLDB1BcHBsZSBDZXJ0aWZpY2F0
aW9uIEF1dGhvcml0eTETMBEGA1UECgwKQXBwbGUgSW5jLjELMAkGA1UEBhMCVVMw
HhcNMTQwNDMwMTgxMDA5WhcNMzkwNDMwMTgxMDA5WjBnMRswGQYDVQQDDBJBcHBs
ZSBSb290IENBIC0gRzIxJjAkBgNVBAsMHUFwcGxlIENlcnRpZmljYXRpb24gQXV0
aG9yaXR5MRMwEQYDVQQKDApBcHBsZSBJbmMuMQswCQYDVQQGEwJVUzCCAiIwDQYJ
KoZIhvcNAQEBBQADggIPADCCAgoCggIBANgREkhI2imKScUcx+xuM23+TfvgHN6s
XuI2pyT5f1BrTM65MFQn5bPW7SXmMLYFN14UIhHF6Kob0vuy0gmVOKTvKkmMXT5x
ZgM4+xb1hYjkWpIMBDLyyED7Ul+f9sDx47pFoFDVEovy3d6RhiPw9bZyLgHaC/Yu
OQhfGaFjQQscp5TBhsRTL3b2CtcM0YM/GlMZ81fVJ3/8E7j4ko380yhDPLVoACVd
J2LT3VXdRCCQgzWTxb+4Gftr49wIQuavbfqeQMpOhYV4SbHXw8EwOTKrfl+q04tv
ny0aIWhwZ7Oj8ZhBbZF8+NfbqOdfIRqMM78xdLe40fTgIvS/cjTf94FNcX1RoeKz
8NMoFnNvzcytN31O661A4T+B/fc9Cj6i8b0xlilZ3MIZgIxbdMYs0xBTJh0UT8TU
gWY8h2czJxQI6bR3hDRSj4n4aJgXv8O7qhOTH11UL6jHfPsNFL4VPSQ08prcdUFm
IrQB1guvkJ4M6mL4m1k8COKWNORj3rw31OsMiANDC1CvoDTdUE0V+1ok2Az6DGOe
HwOx4e7hqkP0ZmUoNwIx7wHHHtHMn23KVDpA287PT0aLSmWaasZobNfMmRtHsHLD
d4/E92GcdB/O/WuhwpyUgquUoue9G7q5cDmVF8Up8zlYNPXEpMZ7YLlmQ1A/bmH8
DvmGqmAMQ0uVAgMBAAGjQjBAMB0GA1UdDgQWBBTEmRNsGAPCe8CjoA1/coB6HHcm
jTAPBgNVHRMBAf8EBTADAQH/MA4GA1UdDwEB/wQEAwIBBjANBgkqhkiG9w0BAQwF
AAOCAgEAUabz4vS4PZO/Lc4Pu1vhVRROTtHlznldgX/+tvCHM/jvlOV+3Gp5pxy+
8JS3ptEwnMgNCnWefZKVfhidfsJxaXwU6s+DDuQUQp50DhDNqxq6EWGBeNjxtUVA
eKuowM77fWM3aPbn+6/Gw0vsHzYmE1SGlHKy6gLti23kDKaQwFd1z4xCfVzmMX3z
ybKSaUYOiPjjLUKyOKimGY3xn83uamW8GrAlvacp/fQ+onVJv57byfenHmOZ4VxG
/5IFjPoeIPmGlFYl5bRXOJ3riGQUIUkhOb9iZqmxospvPyFgxYnURTbImHy99v6Z
SYA7LNKmp4gDBDEZt7Y6YUX6yfIjyGNzv1aJMbDZfGKnexWoiIqrOEDCzBL/FePw
N983csvMmOa/orz6JopxVtfnJBtIRD6e/J/JzBrsQzwBvDR4yGn1xuZW7AYJNpDr
FEobXsmII9oDMJELuDY++ee1KG++P+w8j2Ud5cAeh6Squpj9kuNsJnfdBrRkBof0
Tta6SqoWqPQFZ2aWuuJVecMsXUmPgEkrihLHdoBR37q9ZV0+N0djMenl9MU/S60E
inpxLK8JQzcPqOMyT/RFtm2XNuyE9QoB6he7hY1Ck3DDUOUUi78/w0EP3SIEIwiK
um1xRKtzCTrJ+VKACd+66eYWyi4uTLLT3OUEVLLUNIAytbwPF+E=
-----END CERTIFICATE-----
"""

// https://www.apple.com/certificateauthority/AppleRootCA-G3.cer
private let appleRootG3PEM = """
-----BEGIN CERTIFICATE-----
MIICQzCCAcmgAwIBAgIILcX8iNLFS5UwCgYIKoZIzj0EAwMwZzEbMBkGA1UEAwwS
QXBwbGUgUm9vdCBDQSAtIEczMSYwJAYDVQQLDB1BcHBsZSBDZXJ0aWZpY2F0aW9u
IEF1dGhvcml0eTETMBEGA1UECgwKQXBwbGUgSW5jLjELMAkGA1UEBhMCVVMwHhcN
MTQwNDMwMTgxOTA2WhcNMzkwNDMwMTgxOTA2WjBnMRswGQYDVQQDDBJBcHBsZSBS
b290IENBIC0gRzMxJjAkBgNVBAsMHUFwcGxlIENlcnRpZmljYXRpb24gQXV0aG9y
aXR5MRMwEQYDVQQKDApBcHBsZSBJbmMuMQswCQYDVQQGEwJVUzB2MBAGByqGSM49
AgEGBSuBBAAiA2IABJjpLz1AcqTtkyJygRMc3RCV8cWjTnHcFBbZDuWmBSp3ZHtf
TjjTuxxEtX/1H7YyYl3J6YRbTzBPEVoA/VhYDKX1DyxNB0cTddqXl5dvMVztK517
IDvYuVTZXpmkOlEKMaNCMEAwHQYDVR0OBBYEFLuw3qFYM4iapIqZ3r6966/ayySr
MA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgEGMAoGCCqGSM49BAMDA2gA
MGUCMQCD6cHEFl4aXTQY2e3v9GwOAEZLuN+yRhHFD/3meoyhpmvOwgPUnPWTxnS4
at+qIxUCMG1mihDK1A3UT82NQz60imOlM27jbdoXt2QfyFMm+YhidDkLF1vLUagM
6BgD56KyKA==
-----END CERTIFICATE-----
"""
#endif
