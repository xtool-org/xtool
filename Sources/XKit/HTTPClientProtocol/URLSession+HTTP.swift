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

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard restrictRedirectsToOrigin,
                  let original = task.originalRequest?.url,
                  let target = request.url
            else {
                completionHandler(request)
                return
            }
            let sameAuthority = original.scheme == target.scheme
                && original.host == target.host
                && original.port == target.port
            completionHandler(sameAuthority ? request : nil)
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
        clientDelegate.webSocketCallbacks.withValue {
            $0[task] = {
                eventContinuation.yield($0)
                eventContinuation.finish()
            }
        }
        task.resume()
        let outcome = await withTaskCancellationHandler {
            await event.first { _ in true }
        } onCancel: {
            task.cancel()
        }
        if Task.isCancelled {
            task.cancel()
            throw CancellationError()
        }
        switch outcome {
        case .opened:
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
        switch try await task.receive() {
        case .data(let data): .data(data)
        case .string(let text): .text(text)
        @unknown default: .data(Data())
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
