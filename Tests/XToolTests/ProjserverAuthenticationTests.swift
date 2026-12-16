@testable import Projserver
import Dependencies
import NIOPosix
import Testing

struct ProjserverAuthenticationTests {
    @Test(arguments: [
        ProjserverRequestPacket.authenticate(token: "wrong"),
        .run(id: 1, arguments: [], workingDirectory: "/"),
        .shutdown,
        .cancel(id: 1),
        .input(id: 1, data: nil),
    ])
    func unauthenticatedRequestsCannotControlServer(_ packet: ProjserverRequestPacket) async throws {
        let server = try await TestProjserver.start(commands: Projserver(identity: ProjserverIdentity(baseVersion: "test")))
        defer { await server.close() }
        let raw = try await server.connectRaw()
        defer { raw.close() }
        _ = try await ProjserverClient(options: ProjserverServerOptions()).receiveHello(raw)
        try await raw.send(packet).get()
        var packets = raw.packets.makeAsyncIterator()
        #expect(try await packets.next() == nil)
        #expect(server.channel.isActive)
        let valid = try await server.connect()
        valid.close()
    }

    @Test(arguments: [true, false])
    func incorrectClientOrServerTokenFailsHandshake(changeServerToken: Bool) async throws {
        let server = try await TestProjserver.start(commands: Projserver(identity: ProjserverIdentity(baseVersion: "test")))
        defer { await server.close() }
        var endpoint = server.endpoint
        if changeServerToken {
            endpoint.authentication.serverToken = "wrong"
        } else {
            endpoint.authentication.clientToken = "wrong"
        }
        do {
            let connected = try await ProjserverClient(options: ProjserverServerOptions()).connect(to: endpoint)
            connected.connection.close()
            Issue.record("Expected authentication failure")
        } catch {}
        #expect(server.channel.isActive)
    }

    @Test(.timeLimit(.minutes(1)))
    func unauthenticatedConnectionsExpire() async throws {
        let commands = withDependencies {
            $0.projserverHandshakeTimeout = .milliseconds(200)
        } operation: { Projserver(identity: ProjserverIdentity(baseVersion: "test")) }
        let server = try await TestProjserver.start(commands: commands)
        defer { await server.close() }
        let raw = try await server.connectRaw()
        defer { raw.close() }
        _ = try await ProjserverClient(options: ProjserverServerOptions()).receiveHello(raw)
        var packets = raw.packets.makeAsyncIterator()
        #expect(try await packets.next() == nil)
        #expect(server.channel.isActive)
    }

    @Test(.timeLimit(.minutes(1)))
    func clientDoesNotSendTokenToUnrecognizedServer() async throws {
        let (received, requests) = AsyncStream.makeStream(of: ProjserverRequestPacket.self)
        let listener = try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup)
            .childChannelInitializer { channel in
                ProjserverServerConnection.install(on: channel).map { connection in
                    _ = Task {
                        defer { connection.close(); requests.finish() }
                        do {
                            try await connection.send(.hello(
                                identity: ProjserverIdentity(baseVersion: "test"), isDraining: false, token: "wrong"
                            )).get()
                            for try await packet in connection.packets { requests.yield(packet) }
                        } catch {}
                    }
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        defer { try? await listener.close().get() }
        let endpoint = ProjserverEndpoint(
            port: try #require(listener.localAddress?.port), authentication: .init(), project: "/workspace"
        )
        do {
            let connected = try await ProjserverClient(options: ProjserverServerOptions()).connect(to: endpoint)
            connected.connection.close()
            Issue.record("Expected server token mismatch")
        } catch {}
        var packets = received.makeAsyncIterator()
        #expect(await packets.next() == nil)
    }
}
