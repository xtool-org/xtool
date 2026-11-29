import Foundation
import ConcurrencyExtras
import Dependencies
import Testing
import XUtils
@testable import XKit

struct ADIDataProviderTests {
    private struct CountingStorage: KeyValueStorage {
        let backing = MemoryKeyValueStorage()
        let writes = LockIsolated<[String: Int]>([:])

        func data(forKey key: String) throws -> Data? { try backing.data(forKey: key) }
        func setData(_ data: Data?, forKey key: String) throws {
            writes.withValue { $0[key, default: 0] += 1 }
            try backing.setData(data, forKey: key)
        }
    }

    private struct FailingReadStorage: KeyValueStorage {
        struct ReadError: Error {}
        let writes = LockIsolated(0)

        func data(forKey key: String) throws -> Data? { throw ReadError() }
        func setData(_ data: Data?, forKey key: String) throws {
            writes.withValue { $0 += 1 }
        }
    }

    private struct StubProvider: RawADIProvider {
        let providerID: String
        var isLocal = true
        var onReset: (@Sendable () async -> Void)?
        let otp: @Sendable (inout UInt64, inout Data) async throws -> (Data, Data)

        func localUserID(for userID: UUID) -> String { userID.uuidString }

        func clientInfo() async throws -> ClientInfoWithUserAgent {
            .init(clientInfo: "client", akdUserAgent: "agent")
        }

        func startProvisioning(spim: Data, userID: UUID) async throws -> (RawADIProvisioningSession, Data) {
            Issue.record("Cached provisioning should be reused")
            throw CancellationError()
        }

        func requestOTP(
            userID: UUID,
            routingInfo: inout UInt64,
            provisioningInfo: inout Data
        ) async throws -> (machineID: Data, otp: Data) {
            try await otp(&routingInfo, &provisioningInfo)
        }

        func reset() async {
            await onReset?()
        }
    }

    private static func seed(
        _ storage: some KeyValueStorage,
        providerID: String,
        state: Data,
        routingInfo: String = "123",
        userID: UUID? = nil
    ) throws {
        if let userID {
            try storage.setString(userID.uuidString, forKey: ADIDataProvider.localUserUIDKey)
        }
        if providerID == ADIDataProvider.legacyProviderID {
            try storage.setString(providerID, forKey: ADIDataProvider.providerIDKey)
        }
        try storage.setData(state, forKey: ADIDataProvider.provisioningKey(for: providerID))
        try storage.setString(routingInfo, forKey: ADIDataProvider.routingInfoKey(for: providerID))
    }

    @Test func unchangedOTPStateDoesNotWriteStorage() async throws {
        let tmp = try TemporaryDirectory(name: "adi-unchanged")
        let storage = CountingStorage()
        let stub = StubProvider(providerID: "test-unchanged-adi") { _, _ in
            (Data("machine".utf8), Data("otp".utf8))
        }
        try Self.seed(storage.backing, providerID: stub.providerID, state: Data("old".utf8))
        try await withDependencies {
            $0.persistentDirectory = tmp.url
            $0.keyValueStorage = storage
            $0.rawADIProvider = stub
        } operation: {
            let provider = ADIDataProvider()
            _ = try await provider.fetchAnisetteData()
            _ = try await provider.fetchAnisetteData()
            #expect(storage.writes.value[ADIDataProvider.provisioningKey(for: stub.providerID)] == nil)
            #expect(storage.writes.value[ADIDataProvider.routingInfoKey(for: stub.providerID)] == nil)
        }
    }

    @Test func concurrentRequestsAdvanceStateOnceEach() async throws {
        let tmp = try TemporaryDirectory(name: "adi-concurrent")
        let storage = MemoryKeyValueStorage()
        let stub = StubProvider(providerID: "test-incrementing-adi") { _, provisioningInfo in
            let previous = provisioningInfo[provisioningInfo.startIndex]
            try await Task.sleep(for: .milliseconds(50))
            provisioningInfo = Data([previous + 1])
            return (Data("machine".utf8), Data([previous]))
        }
        try Self.seed(storage, providerID: stub.providerID, state: Data([0]))
        try await withDependencies {
            $0.persistentDirectory = tmp.url
            $0.keyValueStorage = storage
            $0.rawADIProvider = stub
        } operation: {
            let first = ADIDataProvider()
            let second = ADIDataProvider()
            async let firstData = first.fetchAnisetteData()
            async let secondData = second.fetchAnisetteData()
            let passwords = try await [firstData.oneTimePassword, secondData.oneTimePassword]
            #expect(Set(passwords) == Set([Data([0]).base64EncodedString(), Data([1]).base64EncodedString()]))
            #expect(try storage.data(forKey: ADIDataProvider.provisioningKey(for: stub.providerID)) == Data([2]))
        }
    }

    private static let updatingProvider = StubProvider(providerID: "test-local-adi") { routingInfo, provisioningInfo in
        #expect(provisioningInfo == Data("old".utf8))
        #expect(routingInfo == 123)
        provisioningInfo = Data("new".utf8)
        routingInfo = 456
        return (Data("machine".utf8), Data("otp".utf8))
    }

    @Test func persistsUpdatedOTPStateAndRoutingInfo() async throws {
        let tmp = try TemporaryDirectory(name: "adi-persists")
        let storage = MemoryKeyValueStorage()
        try Self.seed(storage, providerID: Self.updatingProvider.providerID, state: Data("old".utf8))
        try await withDependencies {
            $0.persistentDirectory = tmp.url
            $0.keyValueStorage = storage
            $0.rawADIProvider = Self.updatingProvider
        } operation: {
            let provider = ADIDataProvider()
            let data = try await provider.fetchAnisetteData()
            #expect(data.routingInfo == 456)
            #expect(data.machineID == Data("machine".utf8).base64EncodedString())
            #expect(provider.provisioningData()?.adiPb == Data("new".utf8))
            #expect(provider.provisioningData()?.routingInfo == 456)
            #expect(provider.providerID == Self.updatingProvider.providerID)
            #expect(provider.isLocal)
        }
    }

    @Test func perProviderStateSurvivesSwitchingProviders() throws {
        let storage = MemoryKeyValueStorage()
        let userID = UUID()
        try Self.seed(storage, providerID: OmnisetteADIProvider.id, state: Data("omni".utf8), routingInfo: "11", userID: userID)
        try Self.seed(storage, providerID: "test-local-adi", state: Data("local".utf8), routingInfo: "22", userID: userID)

        withDependencies {
            $0.keyValueStorage = storage
            $0.rawADIProvider = Self.updatingProvider
        } operation: {
            let local = ADIDataProvider()
            #expect(local.provisioningData()?.adiPb == Data("local".utf8))
            #expect(local.provisioningData()?.routingInfo == 22)
        }

        withDependencies {
            $0.keyValueStorage = storage
            $0.rawADIProvider = OmnisetteADIProvider()
        } operation: {
            let omni = ADIDataProvider()
            #expect(omni.provisioningData()?.adiPb == Data("omni".utf8))
            #expect(omni.provisioningData()?.routingInfo == 11)
            #expect(!omni.isLocal)
        }
    }

    @Test func legacyKeysWithMismatchedProviderTagAreIgnored() throws {
        let storage = MemoryKeyValueStorage()
        let userID = UUID()
        try storage.setString(userID.uuidString, forKey: ADIDataProvider.localUserUIDKey)
        try storage.setString("some-other-provider", forKey: ADIDataProvider.providerIDKey)
        try storage.setData(Data("stale".utf8), forKey: "XTLProvisioningInfo")
        try storage.setString("123", forKey: "XTLRoutingInfo")

        withDependencies {
            $0.keyValueStorage = storage
            $0.rawADIProvider = OmnisetteADIProvider()
        } operation: {
            #expect(ADIDataProvider().provisioningData() == nil)
        }
    }

    @Test func changingProviderLeavesOtherProviderStateIntact() throws {
        let storage = MemoryKeyValueStorage()
        let userID = UUID()
        try Self.seed(storage, providerID: OmnisetteADIProvider.id, state: Data("old".utf8), userID: userID)
        withDependencies {
            $0.keyValueStorage = storage
            $0.rawADIProvider = Self.updatingProvider
        } operation: {
            let provider = ADIDataProvider()
            #expect(provider.provisioningData() == nil)
        }
        #expect(try storage.string(forKey: ADIDataProvider.localUserUIDKey) == userID.uuidString)
        #expect(try storage.string(forKey: ADIDataProvider.providerIDKey) == OmnisetteADIProvider.id)
        #expect(try storage.data(forKey: ADIDataProvider.provisioningKey(for: OmnisetteADIProvider.id)) == Data("old".utf8))
    }

    @Test func resetProvisioningClearsAllKnownProvidersAndResetsProvider() async throws {
        let tmp = try TemporaryDirectory(name: "adi-reset")
        let storage = MemoryKeyValueStorage()
        let resetCalled = LockIsolated(false)
        let provider = StubProvider(
            providerID: "test-local-adi",
            onReset: { resetCalled.setValue(true) },
            otp: { _, _ in (Data(), Data()) }
        )
        let userID = UUID()
        try Self.seed(storage, providerID: OmnisetteADIProvider.id, state: Data("omni".utf8), userID: userID)
        try Self.seed(storage, providerID: provider.providerID, state: Data("local".utf8), userID: userID)
        #if os(macOS) || os(Linux)
        try Self.seed(storage, providerID: AnisetteProvider.id, state: Data("v1".utf8), userID: userID)
        #endif

        await withDependencies {
            $0.persistentDirectory = tmp.url
            $0.keyValueStorage = storage
            $0.rawADIProvider = provider
        } operation: {
            await ADIDataProvider().resetProvisioning()
        }

        #expect(resetCalled.value)
        #expect(try storage.data(forKey: ADIDataProvider.provisioningKey(for: OmnisetteADIProvider.id)) == nil)
        #expect(try storage.data(forKey: ADIDataProvider.provisioningKey(for: provider.providerID)) == nil)
        #expect(try storage.string(forKey: ADIDataProvider.providerIDKey) == nil)
        #if os(macOS) || os(Linux)
        #expect(try storage.data(forKey: ADIDataProvider.provisioningKey(for: AnisetteProvider.id)) == nil)
        #endif
    }

    @Test func queuedRequestCancelsImmediatelyWhileGateIsHeld() async throws {
        let tmp = try TemporaryDirectory(name: "adi-cancel")
        let storage = MemoryKeyValueStorage()
        let inOTP = LockIsolated(false)
        let stub = StubProvider(providerID: "test-blocking-adi") { _, _ in
            inOTP.setValue(true)
            try await Task.sleep(for: .seconds(5))
            return (Data("machine".utf8), Data("otp".utf8))
        }
        try Self.seed(storage, providerID: stub.providerID, state: Data("old".utf8))

        try await withDependencies {
            $0.persistentDirectory = tmp.url
            $0.keyValueStorage = storage
            $0.rawADIProvider = stub
        } operation: {
            let provider = ADIDataProvider()
            let holder = Task { try await provider.fetchAnisetteData() }
            defer { holder.cancel() }
            while !inOTP.value {
                try await Task.sleep(for: .milliseconds(5))
            }

            let waiter = Task { try await provider.fetchAnisetteData() }
            try await Task.sleep(for: .milliseconds(20))
            let cancelledAt = ContinuousClock.now
            waiter.cancel()

            await #expect(throws: CancellationError.self) {
                _ = try await waiter.value
            }
            #expect(ContinuousClock.now - cancelledAt < .seconds(1))
        }
    }

    @Test func storageReadErrorPropagatesInsteadOfOverwritingIdentity() async throws {
        let tmp = try TemporaryDirectory(name: "adi-read-error")
        let storage = FailingReadStorage()
        await withDependencies {
            $0.persistentDirectory = tmp.url
            $0.keyValueStorage = storage
            $0.rawADIProvider = Self.updatingProvider
        } operation: {
            let provider = ADIDataProvider()
            await #expect(throws: FailingReadStorage.ReadError.self) {
                _ = try await provider.fetchAnisetteData()
            }
            #expect(storage.writes.value == 0)
        }
    }

    @Test func anisetteProviderOverride() {
        typealias Key = RawADIProviderDependencyKey
        #expect(Key.provider(named: "omnisette") is OmnisetteADIProvider)
        #if os(macOS) || os(Linux)
        #expect(Key.provider(named: nil) is AnisetteProvider)
        #expect(Key.provider(named: "local") is AnisetteProvider)
        #expect(Key.provider(named: "bogus") is AnisetteProvider)
        #else
        #expect(Key.provider(named: nil) is OmnisetteADIProvider)
        #endif
    }
}
