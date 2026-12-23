import Foundation
import Testing
import Dependencies
import HTTPTypes
import OpenAPIRuntime
@testable import XKit

@Suite(.timeLimit(.minutes(1)))
struct TwoFactorAuthTests {
    @Test func acceptedCode() async throws {
        try await validateCode(response: ["ec": 0, "em": ""])
    }

    @Test func acceptedCodeWithoutMessage() async throws {
        try await validateCode(response: ["ec": 0])
    }

    @Test func incorrectCode() async throws {
        await #expect(throws: GrandSlamTwoFactorAuthenticateOperation.Error.incorrectVerificationCode) {
            try await validateCode(response: ["ec": -21669, "em": "Incorrect Verification Code"])
        }
    }

    @Test func incorrectCodeWithoutMessage() async throws {
        await #expect(throws: GrandSlamTwoFactorAuthenticateOperation.Error.incorrectVerificationCode) {
            try await validateCode(response: ["ec": -21669])
        }
    }

    @Test func otherError() async throws {
        let error = await #expect(throws: GrandSlamOperationError.self) {
            try await validateCode(response: ["ec": -1, "em": "Some error"])
        }
        #expect(error?.code == -1)
        #expect(error?.message == "Some error")
    }

    private func validateCode(response: [String: any Sendable]) async throws {
        try await withDependencies {
            $0.httpClient = FakeHTTPClient(validateResponse: response)
            $0.anisetteDataProvider = FakeAnisetteDataProvider()
        } operation: {
            try await GrandSlamTwoFactorAuthenticateOperation(
                client: GrandSlamClient(),
                mode: nil,
                loginData: GrandSlamLoginData(adsid: "adsid", idmsToken: "token", sk: Data(), cookie: Data()),
                delegate: FakeTwoFactorAuthDelegate.shared
            ).perform()
        }
    }
}

private final class FakeTwoFactorAuthDelegate: TwoFactorAuthDelegate {
    // The operation doesn't retain its delegate.
    static let shared = FakeTwoFactorAuthDelegate()

    func fetchCode() async -> String? { "123456" }
}

/// Mimics the GrandSlam endpoints that are used to validate a trusted device code.
private struct FakeHTTPClient: HTTPClientProtocol, ClientTransport {
    let validateResponse: [String: any Sendable]

    var asOpenAPITransport: any ClientTransport { self }

    func send(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let response: [String: Any]
        switch request.path {
        case "/grandslam/GsService2/lookup":
            let keys = [
                "gsService", "secondaryAuth", "trustedDeviceSecondaryAuth",
                "validateCode", "midStartProvisioning", "midFinishProvisioning",
            ]
            response = ["urls": Dictionary(uniqueKeysWithValues: keys.map { ($0, "https://example.com/\($0)") })]
        case "/validateCode":
            #expect(request.headerFields[.init("security-code")!] == "123456")
            response = validateResponse
        default:
            Issue.record("Unexpected request: \(request.path ?? "")")
            response = [:]
        }
        let data = try PropertyListSerialization.data(fromPropertyList: response, format: .xml, options: 0)
        // Errors are reported in the body, so the status is always 200.
        return (HTTPResponse(status: .ok), HTTPBody(data))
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
