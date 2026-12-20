//
//  AnisetteDataProvider.swift
//  XKit
//
//  Created by Kabir Oberai on 19/11/19.
//  Copyright © 2019 Kabir Oberai. All rights reserved.
//

import Foundation
import Dependencies

public protocol AnisetteDataProvider: Sendable {
    /// Stored alongside login data. If the provider reports a new ID, we log out.
    /// 
    /// This is useful when switching Anisette provider implementations if the old
    /// implementation's provisioning data won't work with the new implementation.
    ///
    /// The default implementation returns `nil`.
    var providerID: String? { get }

    /// Verifies that provisioning state can be mutated —
    /// including any cross-process exclusion the mutation
    /// needs — without changing it. Callers run this before
    /// destructive or remote work that a later local save or
    /// reset would have to complete, so a mutation
    /// prerequisite that cannot be met surfaces first
    /// instead of after that work. Throws when mutation
    /// would fail closed.
    func preflightProvisioningMutation() throws

    /// Forgets the provisioning device. A throw of
    /// `ResetProvisioningNotCommittedError` is the only
    /// outcome known not to have committed: the previous
    /// state stays authoritative and callers may restore
    /// what they removed ahead of the reset. Any other
    /// throw means the reset committed or its outcome is
    /// uncertain — including a failure of the commit
    /// write itself — so pre-reset state must stay
    /// removed rather than be restored beside a device
    /// that may already be forgotten.
    func resetProvisioning() async throws
    func provisioningData() -> ProvisioningData?

    func deviceInfo() async throws -> DeviceInfo

    func fetchAnisetteData() async throws -> AnisetteData

    /// Opaque token naming the current reset epoch, if this
    /// provider supports forgetting the device. Capturing it
    /// when an operation begins and passing it back to
    /// `fetchAnisetteData(boundToResetAuthority:)` binds every
    /// preparation of that operation — including retries — to
    /// the epoch it started in, so a reset during the operation
    /// cannot be adopted by a later attempt. Throws when the
    /// epoch cannot be read: a failed read must not be turned
    /// into a valid authority.
    var resetAuthority: String? { get throws }
    func fetchAnisetteData(
        boundToResetAuthority authority: String?
    ) async throws -> AnisetteData
}

/// The reset failed before its commit write was
/// attempted, so it is known not to have committed.
public struct ResetProvisioningNotCommittedError: Error {
    public let underlying: Error

    public init(underlying: Error) {
        self.underlying = underlying
    }
}

public struct ProvisioningData: Hashable, Codable, Sendable {
    public var localUserUID: UUID
    public var routingInfo: UInt64
    public var adiPb: Data
}

extension AnisetteDataProvider {
    public var providerID: String? { nil }
    public func preflightProvisioningMutation() throws {}
    public func provisioningData() -> ProvisioningData? { nil }
    public func resetProvisioning() async throws {}
    public var resetAuthority: String? { nil }
    public func fetchAnisetteData(
        boundToResetAuthority authority: String?
    ) async throws -> AnisetteData {
        try await fetchAnisetteData()
    }
}

extension DependencyValues {
    public var anisetteDataProvider: AnisetteDataProvider {
        get { self[AnisetteDataProviderDependencyKey.self] }
        set { self[AnisetteDataProviderDependencyKey.self] = newValue }
    }
}

private struct AnisetteDataProviderDependencyKey: DependencyKey {
    static let testValue: AnisetteDataProvider = UnimplementedAnisetteDataProvider()
    static let liveValue: AnisetteDataProvider = ADIDataProvider()
}

private struct UnimplementedAnisetteDataProvider: AnisetteDataProvider {
    func fetchAnisetteData() async throws -> AnisetteData {
        let closure: () async throws -> AnisetteData = unimplemented()
        return try await closure()
    }

    func deviceInfo() async throws -> DeviceInfo {
        let closure: () async throws -> DeviceInfo = unimplemented()
        return try await closure()
    }
}
