import Foundation
import XUtils

/// JSON packets framed by a four-byte, big-endian payload length on a stream socket.
enum ProjserverRequestPacket: Codable, Sendable, Equatable {
    case authenticate(token: String)
    case shutdown
    case run(id: Int, arguments: [String], workingDirectory: String, environment: [String: String] = [:])
    case cancel(id: Int)
    /// A chunk of the client's input, or its end (`nil`). Sent in response to ``ProjserverResponsePacket/inputRequest(id:)``.
    case input(id: Int, data: Data?)
}

enum ProjserverResponsePacket: Codable, Sendable, Equatable {
    case hello(identity: ProjserverIdentity, isDraining: Bool, token: String)
    case authenticated
    case output(id: Int, data: Data, stream: OutputStream)
    /// The command is waiting for input. The client doesn't read its input until it's asked to: in the
    /// background, reading a terminal fails, and anything typed ahead belongs to the user's shell.
    case inputRequest(id: Int)
    case finished(id: Int, result: CommandResult)

    typealias OutputStream = CommandOutput.Stream

    enum CommandResult: Codable, Sendable, Equatable {
        case exited(code: Int32)
        case cancelled
    }
}
