import Foundation
import Testing
import Dependencies
import DeveloperAPI
import HTTPTypes
import OpenAPIRuntime
@testable import XKit

@Suite(.timeLimit(.minutes(1)))
struct AssignAppGroupsTests {
    // An app and its extension usually share a group, and they're registered concurrently.
    @Test func concurrentOperationsShareNewGroup() async throws {
        let server = FakeAppGroupServer(simultaneousLists: 2)
        try await withServer(server) {
            async let app = operation(appID: "app").perform()
            async let widget = operation(appID: "widget").perform()
            let groups = try await [app, widget]
            #expect(groups.map { $0.map(\.rawValue) } == [["group.XTL-TEAM.com.example"], ["group.XTL-TEAM.com.example"]])
        }
        #expect(await server.groups == ["group.XTL-TEAM.com.example"])
        #expect(await server.assignments == ["app": ["id-0"], "widget": ["id-0"]])
    }

    @Test func creationErrorIsRethrownIfGroupDoesNotExist() async throws {
        let server = FakeAppGroupServer(simultaneousLists: 1, rejectsCreation: true)
        await withServer(server) {
            await #expect {
                try await operation(appID: "app").perform()
            } throws: {
                ($0 as? DeveloperServicesAPIVersionLegacy.Error)?.code == 35
            }
        }
        #expect(await server.assignments.isEmpty)
    }

    @Test func creationErrorIsRethrownIfGroupsCannotBeRefetched() async throws {
        let server = FakeAppGroupServer(simultaneousLists: 1, rejectsCreation: true, successfulLists: 1)
        await withServer(server) {
            await #expect {
                try await operation(appID: "app").perform()
            } throws: {
                ($0 as? DeveloperServicesAPIVersionLegacy.Error)?.code == 35
            }
        }
        #expect(await server.assignments.isEmpty)
    }

    private func withServer(_ server: FakeAppGroupServer, _ body: () async throws -> Void) async rethrows {
        try await withDependencies {
            $0.httpClient = FakeHTTPClient(server: server)
            $0.anisetteDataProvider = FakeAnisetteDataProvider()
        } operation: {
            try await body()
        }
    }

    private func operation(appID: String) throws -> DeveloperServicesAssignAppGroupsOperation {
        let token = DeveloperServicesLoginToken(adsid: "adsid", token: "token", expiry: .distantFuture)
        return try #require(DeveloperServicesAssignAppGroupsOperation(
            context: SigningContext(auth: .xcode(.init(loginToken: token, teamID: .init(rawValue: "TEAM")))),
            groupIDs: [.init(rawValue: "group.com.example")],
            appID: Components.Schemas.BundleId(_type: .bundleIds, id: appID)
        ))
    }
}

/// Mimics the app group endpoints of Developer Services.
private actor FakeAppGroupServer {
    private(set) var groups: [String] = []
    private(set) var assignments: [String: [String]] = [:]

    private let rejectsCreation: Bool
    private var remainingLists: Int
    private var pendingLists: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// - Parameters:
    ///   - simultaneousLists: Hold list responses until this many have been requested, so that
    ///     every operation sees the same initial state.
    ///   - successfulLists: Fail list requests after this many.
    init(simultaneousLists: Int, rejectsCreation: Bool = false, successfulLists: Int = .max) {
        self.remainingLists = successfulLists
        self.pendingLists = simultaneousLists
        self.rejectsCreation = rejectsCreation
    }

    func respond(to path: String, parameters: [String: Any]) async throws -> Data {
        var response: [String: Any] = ["resultCode": 0]
        if path.contains("listApplicationGroups") {
            guard remainingLists > 0 else {
                return try encode(["resultCode": 1, "userString": "Could not list groups."])
            }
            remainingLists -= 1
            let snapshot = groups
            await waitForOtherLists()
            response["applicationGroupList"] = snapshot.enumerated().map { group(id: $0, identifier: $1) }
        } else if path.contains("addApplicationGroup") {
            let identifier = try #require(parameters["identifier"] as? String)
            if rejectsCreation || groups.contains(identifier) {
                response["resultCode"] = 35
                response["userString"] = "An Application Group with Identifier '\(identifier)' is not available."
            } else {
                groups.append(identifier)
                response["applicationGroup"] = group(id: groups.count - 1, identifier: identifier)
            }
        } else if path.contains("assignApplicationGroupToAppId") {
            let appID = try #require(parameters["appIdId"] as? String)
            assignments[appID] = parameters["applicationGroups"] as? [String]
        } else {
            Issue.record("Unexpected request: \(path)")
        }
        return try encode(response)
    }

    private func encode(_ response: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: response, format: .xml, options: 0)
    }

    private func group(id: Int, identifier: String) -> [String: Any] {
        ["applicationGroup": "id-\(id)", "name": "name", "identifier": identifier]
    }

    private func waitForOtherLists() async {
        guard pendingLists > 0 else { return }
        pendingLists -= 1
        if pendingLists == 0 {
            waiters.forEach { $0.resume() }
            waiters = []
        } else {
            await withCheckedContinuation { waiters.append($0) }
        }
    }
}

private struct FakeHTTPClient: HTTPClientProtocol, ClientTransport {
    let server: FakeAppGroupServer

    var asOpenAPITransport: any ClientTransport { self }

    func send(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let data = try await Data(collecting: #require(body), upTo: .max)
        let parameters = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        let response = try await server.respond(to: request.path ?? "", parameters: #require(parameters))
        return (HTTPResponse(status: .ok), HTTPBody(response))
    }

    func makeWebSocket(url: URL) async throws -> any WebSocketSession {
        throw CancellationError()
    }

    func withEphemeralClient<T>(perform: (any HTTPClientProtocol) async throws -> T) async throws -> T {
        try await perform(self)
    }
}

private struct FakeAnisetteDataProvider: AnisetteDataProvider {
    func deviceInfo() async throws -> DeviceInfo {
        DeviceInfo(deviceID: "device", clientInfo: "client", akdUserAgent: "agent")
    }

    func fetchAnisetteData() async throws -> AnisetteData {
        AnisetteData(
            clientTime: Date(timeIntervalSince1970: 0),
            routingInfo: 0,
            machineID: "machine",
            localUserID: "user",
            oneTimePassword: "password",
            deviceInfo: try await deviceInfo()
        )
    }
}
