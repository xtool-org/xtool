import Foundation
import Testing
import Dependencies
import Crypto
@testable import XKit

private enum TestRawADIError: Error {
    case unexpectedProvisioning
}

private final class RecordingRawADIProvider: RawADIProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var requestedUserIDs: [UUID] = []

    var tracksProvisioningOrigin: Bool { true }
    var legacyProvisioningOrigin: String? { legacyOrigin }

    private let legacyOrigin: String?

    init(legacyOrigin: String? = nil) {
        self.legacyOrigin = legacyOrigin
    }

    var lastRequestedUserID: UUID? {
        lock.lock()
        defer { lock.unlock() }
        return requestedUserIDs.last
    }

    private func recordRequest(for userID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        requestedUserIDs.append(userID)
    }

    func clientInfo() async throws -> ClientInfoWithUserAgent {
        ClientInfoWithUserAgent(clientInfo: "client", akdUserAgent: "agent")
    }

    func startProvisioning(
        spim: Data,
        userID: UUID
    ) async throws -> (RawADIProvisioningSession, Data) {
        throw TestRawADIError.unexpectedProvisioning
    }

    func startProvisioning(
        spim: Data,
        userID: UUID,
        excludingOrigins: Set<String>,
        beforeAttempt: @escaping @Sendable () throws -> Void
    ) async throws -> (RawADIProvisioningSession, Data) {
        try beforeAttempt()
        throw TestRawADIError.unexpectedProvisioning
    }

    func requestOTP(
        userID: UUID,
        routingInfo: inout UInt64,
        provisioningInfo: Data
    ) async throws -> (machineID: Data, otp: Data) {
        recordRequest(for: userID)
        return (Data([1]), Data([2]))
    }

    func requestOTP(
        userID: UUID,
        routingInfo: inout UInt64,
        provisioningInfo: Data,
        origin: String?,
        beforeAttempt: @escaping @Sendable () throws -> Void
    ) async throws -> (machineID: Data, otp: Data) {
        try beforeAttempt()
        recordRequest(for: userID)
        return (Data([1]), Data([2]))
    }
}

private struct FailingKeyValueStorage: KeyValueStorage {
    let underlying: MemoryKeyValueStorage
    let failingKey: String
    let failWrites: Bool

    private struct Failure: Error {}

    func data(forKey key: String) throws -> Data? {
        if key == failingKey, !failWrites { throw Failure() }
        return try underlying.data(forKey: key)
    }

    func setData(_ data: Data?, forKey key: String) throws {
        if key == failingKey, failWrites { throw Failure() }
        try underlying.setData(data, forKey: key)
    }
}

struct AnisetteDataTests {
    @Test(arguments: [
        (0.0, "1970-01-01T00:00:00Z"),
        (1_609_459_200.0, "2021-01-01T00:00:00Z"),
        (1_582_934_400.0, "2020-02-29T00:00:00Z"),
        (1_704_164_645.75, "2024-01-02T03:04:05Z"),
    ])
    func dictionaryFormatsClientTime(timestamp: TimeInterval, expected: String) {
        let data = AnisetteData(
            clientTime: Date(timeIntervalSince1970: timestamp),
            routingInfo: 123,
            machineID: "machine",
            localUserID: "user",
            oneTimePassword: "password",
            deviceInfo: DeviceInfo(
                deviceID: "device",
                clientInfo: "client",
                akdUserAgent: "agent"
            )
        )
        #expect(data.dictionary["X-Apple-I-Client-Time"] == expected)
    }

    @Test
    func interruptedRetryCanRecoverTheCurrentV3Predecessor() throws {
        let storage = MemoryKeyValueStorage()
        let userID = UUID()
        let blob = Data([1, 2, 3])
        let firstReplacement = Data([4, 5, 6])
        let secondReplacement = Data([7, 8, 9])
        let oldRecord: [String: Any] = [
            "routingInfo": 123,
            "provisioningInfo": blob.base64EncodedString(),
            "origin": "https://old-issuer.example",
        ]
        let recordData = try JSONSerialization.data(withJSONObject: oldRecord)
        let backup: [String: Any] = [
            "routingInfo": 123,
            "provisioningInfo": blob.base64EncodedString(),
            "generation": "record:0",
            "publishMarker": "v3-staging:\(digest(secondReplacement))",
            "record": oldRecord,
        ]

        try storage.setString(userID.uuidString, forKey: "XTLLocalUserUID")
        try storage.setString("mac-omnisette", forKey: "XTLADIProviderID")
        try storage.setData(recordData, forKey: "XTLProvisioningRecordV3")
        try storage.setString(
            "v3-staging:\(digest(firstReplacement))",
            forKey: "XTLRoutingInfo"
        )
        try storage.setData(
            JSONSerialization.data(withJSONObject: backup),
            forKey: "XTLProvisioningLegacyBackup"
        )

        let provisioningData = withDependencies {
            $0.keyValueStorage = storage
            $0.rawADIProvider = RecordingRawADIProvider()
        } operation: {
            ADIDataProvider().provisioningData()
        }

        #expect(provisioningData?.routingInfo == 123)
        #expect(provisioningData?.adiPb == blob)
    }

    @Test
    func interruptedRetryCanRecoverTheLegacyOnlyPredecessor() throws {
        // A legacy pair with no V3 record: the first
        // replacement stopped after staging its marker, and
        // the retry stopped after overwriting the preserved
        // copy but before moving that marker. The copy is
        // bound to the retry's marker and carries the
        // still-stored marker as superseded, so the pair
        // remains recoverable instead of being stranded
        // behind routing it cannot use.
        let storage = MemoryKeyValueStorage()
        let userID = UUID()
        let blob = Data([1, 2, 3])
        let firstReplacement = Data([4, 5, 6])
        let secondReplacement = Data([7, 8, 9])
        let predecessor: [String: Any] = [
            "routingInfo": 123,
            "provisioningInfo": blob.base64EncodedString(),
            "origin": "https://old-issuer.example",
        ]
        let backup: [String: Any] = [
            "routingInfo": 123,
            "provisioningInfo": blob.base64EncodedString(),
            "generation": "0",
            "publishMarker": "v3-staging:\(digest(secondReplacement))",
            "record": predecessor,
            "supersededMarker": "v3-staging:\(digest(firstReplacement))",
        ]

        try storage.setString(userID.uuidString, forKey: "XTLLocalUserUID")
        try storage.setString("mac-omnisette", forKey: "XTLADIProviderID")
        try storage.setData(blob, forKey: "XTLProvisioningInfo")
        try storage.setString(
            "v3-staging:\(digest(firstReplacement))",
            forKey: "XTLRoutingInfo"
        )
        try storage.setData(
            JSONSerialization.data(withJSONObject: backup),
            forKey: "XTLProvisioningLegacyBackup"
        )

        let provisioningData = withDependencies {
            $0.keyValueStorage = storage
            $0.rawADIProvider = RecordingRawADIProvider(
                legacyOrigin: "https://old-issuer.example"
            )
        } operation: {
            ADIDataProvider().provisioningData()
        }

        #expect(provisioningData?.routingInfo == 123)
        #expect(provisioningData?.adiPb == blob)
    }

    @Test
    func loadedProvisioningUsesTheRecordsDeviceIdentifier() async throws {
        let storage = MemoryKeyValueStorage()
        let losingProcessID = UUID()
        let winningProcessID = UUID()
        let blob = Data([11, 12, 13])
        let record: [String: Any] = [
            "routingInfo": 456,
            "provisioningInfo": blob.base64EncodedString(),
            "origin": "https://winning-issuer.example",
            "generation": "0",
            "stagedPublish": true,
            "localUserUID": winningProcessID.uuidString,
        ]
        let rawProvider = RecordingRawADIProvider()

        try storage.setString(
            losingProcessID.uuidString, forKey: "XTLLocalUserUID"
        )
        try storage.setString("mac-omnisette", forKey: "XTLADIProviderID")
        try storage.setData(
            JSONSerialization.data(withJSONObject: record),
            forKey: "XTLProvisioningRecordV3"
        )
        try storage.setString(
            "v3:\(digest(blob))", forKey: "XTLRoutingInfo"
        )

        let anisette = try await withDependencies {
            $0.keyValueStorage = storage
            $0.rawADIProvider = rawProvider
        } operation: {
            try await ADIDataProvider().fetchAnisetteData()
        }

        #expect(rawProvider.lastRequestedUserID == winningProcessID)
        #expect(anisette.deviceInfo.deviceID == winningProcessID.uuidString)
    }

    @Test
    func interruptedDefaultReplacementKeepsPredecessorPairReadable() throws {
        // A default-origin replacement interrupted after its
        // V3 record landed but before its blob did: no staging
        // marker overwrote the predecessor's numeric routing,
        // so the complete predecessor pair stays authoritative
        // — readable by this version and by a sequential
        // rollback alike — instead of being stranded.
        let storage = MemoryKeyValueStorage()
        let predecessorBlob = Data([1, 2, 3])
        let replacementBlob = Data([4, 5, 6])
        let replacement: [String: Any] = [
            "routingInfo": 456,
            "provisioningInfo": replacementBlob.base64EncodedString(),
            "origin": "https://old-issuer.example",
            "generation": "0",
            "stagedPublish": true,
        ]

        try storage.setString(UUID().uuidString, forKey: "XTLLocalUserUID")
        try storage.setString("mac-omnisette", forKey: "XTLADIProviderID")
        try storage.setData(predecessorBlob, forKey: "XTLProvisioningInfo")
        try storage.setString("123", forKey: "XTLRoutingInfo")
        try storage.setData(
            JSONSerialization.data(withJSONObject: replacement),
            forKey: "XTLProvisioningRecordV3"
        )

        let provisioningData = withDependencies {
            $0.keyValueStorage = storage
            $0.rawADIProvider = RecordingRawADIProvider(
                legacyOrigin: "https://old-issuer.example"
            )
        } operation: {
            ADIDataProvider().provisioningData()
        }

        #expect(provisioningData?.routingInfo == 123)
        #expect(provisioningData?.adiPb == predecessorBlob)
    }

    @Test
    func deferredMirrorKeepsPredecessorPairAndUsesReplacement()
        throws
    {
        // A mirrored replacement whose routing differs
        // from the predecessor pair's: the legacy keys
        // retain that pair whole for an older binary —
        // never the replacement blob beside the
        // predecessor's routing — while this version
        // reads the complete V3 replacement bound to the
        // retained pair by the preserved copy.
        let storage = MemoryKeyValueStorage()
        let predecessorID = UUID()
        let replacementID = UUID()
        let predecessorBlob = Data([1, 2, 3])
        let replacementBlob = Data([4, 5, 6])
        let predecessor: [String: Any] = [
            "routingInfo": 123,
            "provisioningInfo": predecessorBlob.base64EncodedString(),
            "origin": "https://old-issuer.example",
            "localUserUID": predecessorID.uuidString,
        ]
        let replacement: [String: Any] = [
            "routingInfo": 456,
            "provisioningInfo": replacementBlob.base64EncodedString(),
            "origin": "https://old-issuer.example",
            "generation": "0",
            "stagedPublish": true,
            "localUserUID": replacementID.uuidString,
        ]
        let backup: [String: Any] = [
            "routingInfo": 123,
            "provisioningInfo": predecessorBlob.base64EncodedString(),
            "generation": "0",
            "publishMarker": "v3-staging:\(digest(replacementBlob))",
            "record": predecessor,
            "deferredMirror": predecessor,
        ]

        try storage.setString(UUID().uuidString, forKey: "XTLLocalUserUID")
        try storage.setString("mac-omnisette", forKey: "XTLADIProviderID")
        try storage.setData(predecessorBlob, forKey: "XTLProvisioningInfo")
        try storage.setString("123", forKey: "XTLRoutingInfo")
        try storage.setData(
            JSONSerialization.data(withJSONObject: replacement),
            forKey: "XTLProvisioningRecordV3"
        )
        try storage.setData(
            JSONSerialization.data(withJSONObject: backup),
            forKey: "XTLProvisioningLegacyBackup"
        )

        let provisioningData = withDependencies {
            $0.keyValueStorage = storage
            $0.rawADIProvider = RecordingRawADIProvider(
                legacyOrigin: "https://old-issuer.example"
            )
        } operation: {
            ADIDataProvider().provisioningData()
        }

        #expect(provisioningData?.routingInfo == 456)
        #expect(provisioningData?.adiPb == replacementBlob)
        #expect(provisioningData?.localUserUID == replacementID)
    }

    @Test
    func nondefaultReplacementKeepsDeferredBinding() throws {
        // A nondefault replacement beside a deferred
        // mirror carries the predecessor's binding in
        // its preserved copy. Stopping after that copy
        // landed reads the committed predecessor, and
        // stopping after the replacement record landed
        // reads the replacement — never the retained
        // pair adopted over either.
        let retainedBlob = Data([1, 2, 3])
        let predecessorBlob = Data([4, 5, 6])
        let replacementBlob = Data([7, 8, 9])
        let retained: [String: Any] = [
            "routingInfo": 123,
            "provisioningInfo": retainedBlob.base64EncodedString(),
            "origin": "https://old-issuer.example",
            "localUserUID": UUID().uuidString,
        ]
        let predecessor: [String: Any] = [
            "routingInfo": 456,
            "provisioningInfo": predecessorBlob.base64EncodedString(),
            "origin": "https://old-issuer.example",
            "generation": "0",
            "stagedPublish": true,
            "localUserUID": UUID().uuidString,
        ]
        let replacement: [String: Any] = [
            "routingInfo": 789,
            "provisioningInfo": replacementBlob.base64EncodedString(),
            "origin": "https://new-issuer.example",
            "generation": "0",
            "stagedPublish": true,
            "localUserUID": UUID().uuidString,
        ]
        let backup: [String: Any] = [
            "routingInfo": 456,
            "provisioningInfo": predecessorBlob.base64EncodedString(),
            "generation": "0",
            "publishMarker": "v3-staging:\(digest(replacementBlob))",
            "record": predecessor,
            "supersededMarker": "v3-staging:\(digest(predecessorBlob))",
            "deferredMirror": retained,
        ]

        func provisioningData(
            storedRecord: [String: Any]
        ) throws -> ProvisioningData? {
            let storage = MemoryKeyValueStorage()
            try storage.setString(
                UUID().uuidString, forKey: "XTLLocalUserUID"
            )
            try storage.setString(
                "mac-omnisette", forKey: "XTLADIProviderID"
            )
            try storage.setData(
                retainedBlob, forKey: "XTLProvisioningInfo"
            )
            try storage.setString("123", forKey: "XTLRoutingInfo")
            try storage.setData(
                JSONSerialization.data(withJSONObject: storedRecord),
                forKey: "XTLProvisioningRecordV3"
            )
            try storage.setData(
                JSONSerialization.data(withJSONObject: backup),
                forKey: "XTLProvisioningLegacyBackup"
            )
            return withDependencies {
                $0.keyValueStorage = storage
                $0.rawADIProvider = RecordingRawADIProvider(
                    legacyOrigin: "https://old-issuer.example"
                )
            } operation: {
                ADIDataProvider().provisioningData()
            }
        }

        let beforeRecord = try provisioningData(
            storedRecord: predecessor
        )
        #expect(beforeRecord?.routingInfo == 456)
        #expect(beforeRecord?.adiPb == predecessorBlob)

        let afterRecord = try provisioningData(
            storedRecord: replacement
        )
        #expect(afterRecord?.routingInfo == 789)
        #expect(afterRecord?.adiPb == replacementBlob)
    }

    @Test
    func nondefaultReplacementWithEqualRoutingIsPreserved() throws {
        // A nondefault replacement whose routing equals
        // the retained pair's still defers its legacy
        // cleanup beside that pair, so an older binary
        // can reuse the default-origin provisioning.
        // The committed replacement, bound by marker,
        // epoch and the exact retained pair, is what
        // this version reads — not the retained pair.
        let retainedBlob = Data([1, 2, 3])
        let predecessorBlob = Data([4, 5, 6])
        let replacementBlob = Data([7, 8, 9])
        let retained: [String: Any] = [
            "routingInfo": 123,
            "provisioningInfo": retainedBlob.base64EncodedString(),
            "origin": "https://old-issuer.example",
            "localUserUID": UUID().uuidString,
        ]
        let predecessor: [String: Any] = [
            "routingInfo": 123,
            "provisioningInfo": predecessorBlob.base64EncodedString(),
            "origin": "https://old-issuer.example",
            "generation": "0",
            "stagedPublish": true,
            "localUserUID": UUID().uuidString,
        ]
        let replacementID = UUID()
        let replacement: [String: Any] = [
            "routingInfo": 123,
            "provisioningInfo": replacementBlob.base64EncodedString(),
            "origin": "https://new-issuer.example",
            "generation": "0",
            "stagedPublish": true,
            "localUserUID": replacementID.uuidString,
        ]
        let backup: [String: Any] = [
            "routingInfo": 123,
            "provisioningInfo": predecessorBlob.base64EncodedString(),
            "generation": "0",
            "publishMarker": "v3-staging:\(digest(replacementBlob))",
            "record": predecessor,
            "deferredMirror": retained,
        ]
        let storage = MemoryKeyValueStorage()
        try storage.setString(UUID().uuidString, forKey: "XTLLocalUserUID")
        try storage.setString("mac-omnisette", forKey: "XTLADIProviderID")
        try storage.setData(retainedBlob, forKey: "XTLProvisioningInfo")
        try storage.setString("123", forKey: "XTLRoutingInfo")
        try storage.setData(
            JSONSerialization.data(withJSONObject: replacement),
            forKey: "XTLProvisioningRecordV3"
        )
        try storage.setData(
            JSONSerialization.data(withJSONObject: backup),
            forKey: "XTLProvisioningLegacyBackup"
        )

        let provisioningData = withDependencies {
            $0.keyValueStorage = storage
            $0.rawADIProvider = RecordingRawADIProvider(
                legacyOrigin: "https://old-issuer.example"
            )
        } operation: {
            ADIDataProvider().provisioningData()
        }

        #expect(provisioningData?.routingInfo == 123)
        #expect(provisioningData?.adiPb == replacementBlob)
        #expect(provisioningData?.localUserUID == replacementID)
    }

    @Test
    func interruptedMirrorRecoversPredecessorSavedUUID() throws {
        // A replacement interrupted after its V3 record
        // landed but before its blob did, beside the
        // predecessor's complete pair: the pair is
        // recovered whole, with the predecessor's saved
        // UUID rather than this process's.
        let storage = MemoryKeyValueStorage()
        let predecessorID = UUID()
        let predecessorBlob = Data([1, 2, 3])
        let replacementBlob = Data([4, 5, 6])
        let predecessor: [String: Any] = [
            "routingInfo": 123,
            "provisioningInfo": predecessorBlob.base64EncodedString(),
            "origin": "https://old-issuer.example",
            "localUserUID": predecessorID.uuidString,
        ]
        let replacement: [String: Any] = [
            "routingInfo": 123,
            "provisioningInfo": replacementBlob.base64EncodedString(),
            "origin": "https://old-issuer.example",
            "generation": "0",
            "stagedPublish": true,
        ]
        let backup: [String: Any] = [
            "routingInfo": 123,
            "provisioningInfo": predecessorBlob.base64EncodedString(),
            "generation": "0",
            "publishMarker": "v3-staging:\(digest(replacementBlob))",
            "record": predecessor,
            "deferredMirror": predecessor,
        ]

        try storage.setString(UUID().uuidString, forKey: "XTLLocalUserUID")
        try storage.setString("mac-omnisette", forKey: "XTLADIProviderID")
        try storage.setData(predecessorBlob, forKey: "XTLProvisioningInfo")
        try storage.setString("123", forKey: "XTLRoutingInfo")
        try storage.setData(
            JSONSerialization.data(withJSONObject: replacement),
            forKey: "XTLProvisioningRecordV3"
        )
        try storage.setData(
            JSONSerialization.data(withJSONObject: backup),
            forKey: "XTLProvisioningLegacyBackup"
        )

        let provisioningData = withDependencies {
            $0.keyValueStorage = storage
            $0.rawADIProvider = RecordingRawADIProvider(
                legacyOrigin: "https://old-issuer.example"
            )
        } operation: {
            ADIDataProvider().provisioningData()
        }

        #expect(provisioningData?.routingInfo == 123)
        #expect(provisioningData?.adiPb == predecessorBlob)
        #expect(provisioningData?.localUserUID == predecessorID)
    }

    @Test
    func resetFailureDistinguishesCommitment() throws {
        // Only a failure before the commit write is
        // known not to have committed; a failure of the
        // commit write itself, or of cleanup after it,
        // must not read as a reset that did not happen.
        func resetError(
            failingKey: String, failWrites: Bool
        ) throws -> Error? {
            let storage = MemoryKeyValueStorage()
            try storage.setString(
                UUID().uuidString, forKey: "XTLLocalUserUID"
            )
            try storage.setString(
                "mac-omnisette", forKey: "XTLADIProviderID"
            )
            try storage.setData(
                Data([1, 2, 3]), forKey: "XTLProvisioningInfo"
            )
            try storage.setString("123", forKey: "XTLRoutingInfo")
            let failing = FailingKeyValueStorage(
                underlying: storage,
                failingKey: failingKey,
                failWrites: failWrites
            )
            return withDependencies {
                $0.keyValueStorage = failing
                $0.rawADIProvider = RecordingRawADIProvider()
            } operation: {
                do {
                    try ADIDataProvider().resetProvisioning()
                    return nil
                } catch {
                    return error
                }
            }
        }

        let precommit = try resetError(
            failingKey: "XTLProvisioningGeneration",
            failWrites: false
        )
        #expect(precommit is ResetProvisioningNotCommittedError)

        let commitWrite = try resetError(
            failingKey: "XTLProvisioningResetTombstone",
            failWrites: true
        )
        #expect(commitWrite != nil)
        #expect(!(commitWrite is ResetProvisioningNotCommittedError))

        let cleanup = try resetError(
            failingKey: "XTLRoutingInfo", failWrites: true
        )
        #expect(cleanup != nil)
        #expect(!(cleanup is ResetProvisioningNotCommittedError))
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}
