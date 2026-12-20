//
//  URLSession+HTTPClientProtocol.swift
//
//
//  Created by Kabir Oberai on 05/05/21.
//

#if !os(Linux)
import Foundation
import ConcurrencyExtras
import OpenAPIRuntime
import OpenAPIURLSession
import Dependencies

public struct UnknownHTTPError: Error {}

extension HTTPClientDependencyKey: DependencyKey {
    public static let liveValue: HTTPClientProtocol = Client()
}

private struct Client: HTTPClientProtocol {
    final class ClientDelegate: NSObject, URLSessionWebSocketDelegate, URLSessionTaskDelegate {
        /// When true, redirects to a different authority (or a
        /// scheme downgrade) are refused before the body is resent.
        let restrictRedirectsToOrigin: Bool

        init(restrictRedirectsToOrigin: Bool = false) {
            self.restrictRedirectsToOrigin = restrictRedirectsToOrigin
        }

        /// Effective port, so an explicit default port (":443")
        /// and an implicit one are the same authority. WebSocket
        /// schemes share their HTTP counterparts' defaults.
        static func effectivePort(of url: URL) -> Int? {
            if let port = url.port { return port }
            switch url.scheme?.lowercased() {
            case "https", "wss": return 443
            case "http", "ws": return 80
            default: return nil
            }
        }

        static func isSameAuthority(_ lhs: URL, _ rhs: URL) -> Bool {
            // ws/wss and http/https are the same authority family;
            // anything else must match exactly, so a downgrade
            // from https to http is still refused.
            func family(_ scheme: String?) -> String? {
                switch scheme?.lowercased() {
                case "https", "wss": return "secure"
                case "http", "ws": return "plain"
                default: return scheme?.lowercased()
                }
            }
            return family(lhs.scheme) == family(rhs.scheme)
                && lhs.host?.lowercased() == rhs.host?.lowercased()
                && effectivePort(of: lhs) == effectivePort(of: rhs)
        }

        /// WebSocket upgrade redirects offered per task, and
        /// whether the offered target was verified to stay on
        /// the configured authority. Recorded because a direct
        /// upgrade may open without a response URL naming the
        /// reached authority: with no redirect offered (or only
        /// a verified same-authority one) the socket is on the
        /// configured authority, while a refused redirect must
        /// never result in an accepted socket.
        let webSocketRedirects = LockIsolated<[
            URLSessionWebSocketTask: Bool
        ]>([:])

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            // WebSocket tasks here carry provisioning material
            // bound to the configured server, so their upgrade
            // redirects are always restricted to that authority,
            // not only on redirect-restricted clients.
            let restricted = restrictRedirectsToOrigin
                || task is URLSessionWebSocketTask
            guard restricted else {
                completionHandler(request)
                return
            }
            // Fail closed: a restricted redirect whose origin or
            // target cannot be established is refused, never
            // followed on the assumption it stayed on-authority.
            let verified = task.originalRequest?.url.flatMap { original in
                request.url.map { Self.isSameAuthority(original, $0) }
            } ?? false
            if let webSocketTask = task as? URLSessionWebSocketTask {
                webSocketRedirects.withValue {
                    // Once an unverified redirect was offered,
                    // a later verified one cannot rehabilitate
                    // the task.
                    $0[webSocketTask] = ($0[webSocketTask] ?? true)
                        && verified
                }
            }
            completionHandler(verified ? request : nil)
        }

        enum WebSocketOpenOutcome: Sendable {
            case opened
            case closed(URLSessionWebSocketTask.CloseCode)
            case failed(URLError.Code)
        }

        let webSocketCallbacks = LockIsolated<[
            URLSessionWebSocketTask: @Sendable (WebSocketOpenOutcome) -> Void
        ]>([:])

        func urlSession(
            _ session: URLSession,
            webSocketTask: URLSessionWebSocketTask,
            didOpenWithProtocol protocol: String?
        ) {
            webSocketCallbacks.withValue { $0.removeValue(forKey: webSocketTask) }?(.opened)
        }

        func urlSession(
            _ session: URLSession,
            webSocketTask: URLSessionWebSocketTask,
            didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
            reason: Data?
        ) {
            webSocketCallbacks.withValue { $0.removeValue(forKey: webSocketTask) }?(.closed(closeCode))
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didCompleteWithError error: Error?
        ) {
            // A rejected upgrade (e.g. HTTP 503) may be reported
            // only here, with no open/close callback. Settle the
            // pending wait so retry/fallback can proceed. After a
            // successful open or a close, the callback is already
            // removed and this is a no-op.
            guard let webSocketTask = task as? URLSessionWebSocketTask else {
                return
            }
            let code = (error as? URLError)?.code ?? .unknown
            webSocketCallbacks.withValue {
                $0.removeValue(forKey: webSocketTask)
            }?(.failed(code))
        }

        func urlSession(
            _ session: URLSession,
            didReceive challenge: URLAuthenticationChallenge
        ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            if ProcessInfo.processInfo.environment["XTL_DISABLE_TLS_VALIDATION"] == "1",
               let trust = challenge.protectionSpace.serverTrust {
                return (.useCredential, URLCredential(trust: trust))
            } else {
                return (.performDefaultHandling, nil)
            }
        }
    }

    private let clientDelegate: ClientDelegate
    private let session: URLSession

    init(restrictRedirectsToOrigin: Bool = false) {
        self.clientDelegate = ClientDelegate(
            restrictRedirectsToOrigin: restrictRedirectsToOrigin
        )
        // no need for cert handling since the Apple Root CA is already
        // installed on any devices which support the Security APIs which
        // would have been required to add the custom root anyway
        self.session = URLSession(configuration: .ephemeral, delegate: clientDelegate, delegateQueue: .main)
    }

    var asOpenAPITransport: any ClientTransport {
        URLSessionTransport(configuration: .init(session: session))
    }

    func withEphemeralClient<T>(
        perform: (any HTTPClientProtocol) async throws -> T
    ) async throws -> T {
        let ephemeralClient = Client()
        let result = await Result { try await perform(ephemeralClient) }
        ephemeralClient.session.finishTasksAndInvalidate()
        return try result.get()
    }

    func withRedirectRestrictedClient<T>(
        perform: (any HTTPClientProtocol) async throws -> T
    ) async throws -> T {
        let restrictedClient = Client(restrictRedirectsToOrigin: true)
        let result = await Result { try await perform(restrictedClient) }
        restrictedClient.session.finishTasksAndInvalidate()
        return try result.get()
    }

    public func makeWebSocket(url: URL) async throws -> any WebSocketSession {
        let task = session.webSocketTask(with: url)
        let (event, eventContinuation) = AsyncStream<
            ClientDelegate.WebSocketOpenOutcome
        >.makeStream()
        defer {
            clientDelegate.webSocketRedirects.withValue {
                $0.removeValue(forKey: task)
            }
        }
        clientDelegate.webSocketCallbacks.withValue {
            $0[task] = {
                eventContinuation.yield($0)
                eventContinuation.finish()
            }
        }
        task.resume()
        enum OpenWaitResult: Sendable {
            case callback(ClientDelegate.WebSocketOpenOutcome?)
            case timedOut
        }
        let timeoutTriggered = LockIsolated(false)
        let waitResult = try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: OpenWaitResult.self) { group in
                group.addTask {
                    .callback(await event.first { _ in true })
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(30))
                    timeoutTriggered.setValue(true)
                    task.cancel()
                    return .timedOut
                }
                defer { group.cancelAll() }
                guard let result = try await group.next() else {
                    throw CancellationError()
                }
                return result
            }
        } onCancel: {
            task.cancel()
        }
        if Task.isCancelled {
            task.cancel()
            throw CancellationError()
        }
        if timeoutTriggered.value {
            throw URLError(.timedOut)
        }
        let outcome: ClientDelegate.WebSocketOpenOutcome?
        switch waitResult {
        case .callback(let result):
            outcome = result
        case .timedOut:
            throw URLError(.timedOut)
        }
        let redirectVerified = clientDelegate.webSocketRedirects
            .withValue { $0[task] }
        switch outcome {
        case .opened:
            // Provisioning material must stay with the
            // configured server. This file is Darwin-only
            // (`#if !os(Linux)` above); on Apple platforms
            // URLSession calls the redirection delegate before
            // a WebSocket handshake completes, so a redirect
            // that was not recorded here did not happen. The
            // Linux transport is AsyncHTTPClient, whose
            // upgrader does not follow redirects at all. If the
            // response names the
            // authority actually reached, it must match. A
            // direct upgrade may open without a response URL;
            // that is accepted only when the delegate saw no
            // redirect for this task, or only redirects it
            // verified stayed on-authority before allowing
            // them. A refused redirect that somehow opened is
            // rejected, never assumed safe.
            if let reached = task.response?.url {
                guard ClientDelegate.isSameAuthority(url, reached)
                else {
                    task.cancel(with: .normalClosure, reason: nil)
                    throw URLError(.cannotConnectToHost)
                }
            } else if redirectVerified == false {
                task.cancel(with: .normalClosure, reason: nil)
                throw URLError(.cannotConnectToHost)
            }
            return WebSocketSessionWrapper(task: task)
        case .closed(let code):
            throw Errors.webSocketClosed(code)
        case .failed(let code):
            throw URLError(code)
        case nil:
            // Stream finished without an outcome: never treat an
            // unopened socket as connected.
            task.cancel()
            throw URLError(.unknown)
        }
    }

    enum Errors: Error {
        case webSocketClosed(URLSessionWebSocketTask.CloseCode)
    }
}

private final class WebSocketSessionWrapper: WebSocketSession {
    let task: URLSessionWebSocketTask

    init(task: URLSessionWebSocketTask) {
        self.task = task
    }

    func receive() async throws -> WebSocketMessage {
        // Bound a connected-but-silent peer like the Linux
        // transport does, instead of leaving fallback to
        // the session's idle timeout: on the deadline the
        // task is cancelled outright, since a silent peer
        // cannot be relied on to acknowledge a graceful
        // close. Normal completion still closes gracefully
        // through close().
        let task = task
        // The timer only reports its outcome; the parent
        // cancels the task only when the timeout is the
        // outcome selected, so a timer that fired just as
        // a message arrived cannot cancel the socket under
        // the successful receive. Caller cancellation is
        // separate: it cancels the task through the
        // handler, since native receive may not observe
        // Swift task cancellation on its own.
        enum Outcome: Sendable {
            case message(WebSocketMessage)
            case timedOut
        }
        let outcome = try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(
                of: Outcome.self
            ) { group in
                group.addTask {
                    switch try await task.receive() {
                    case .data(let data):
                        return .message(.data(data))
                    case .string(let text):
                        return .message(.text(text))
                    @unknown default:
                        return .message(.data(Data()))
                    }
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(30))
                    return .timedOut
                }
                defer { group.cancelAll() }
                let outcome = try await group.next()!
                if case .timedOut = outcome {
                    // Cancelling here also settles the
                    // receive child before the group waits
                    // for it.
                    task.cancel()
                }
                return outcome
            }
        } onCancel: {
            task.cancel()
        }
        switch outcome {
        case .message(let message):
            return message
        case .timedOut:
            throw URLError(.timedOut)
        }
    }

    func send(_ message: WebSocketMessage) async throws {
        let message: URLSessionWebSocketTask.Message = switch message {
        case .data(let data): .data(data)
        case .text(let text): .string(text)
        }
        try await task.send(message)
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
    }
}

extension Optional {
    fileprivate mutating func inoutMap<E>(_ transform: (inout Wrapped) throws(E) -> Void) throws(E) {
        if self != nil { try transform(&self!) }
    }
}

#endif
