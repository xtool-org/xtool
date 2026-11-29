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
    /// Stored alongside login data. If the provider reports a different ID, the
    /// saved login is not used for the active provider.
    ///
    /// This is useful when switching Anisette provider implementations if the old
    /// implementation's provisioning data won't work with the new implementation.
    ///
    /// The default implementation returns `nil`.
    var providerID: String? { get }

    /// Whether anisette data is generated locally on this machine rather than by a remote service.
    var isLocal: Bool { get }

    // This is a suggestion and not a requirement.
    func resetProvisioning() async
    func provisioningData() -> ProvisioningData?

    func deviceInfo() async throws -> DeviceInfo

    func fetchAnisetteData() async throws -> AnisetteData
}

public struct ProvisioningData: Hashable, Codable, Sendable {
    public var localUserUID: UUID
    public var routingInfo: UInt64
    public var adiPb: Data
}

extension AnisetteDataProvider {
    public var providerID: String? { nil }
    public var isLocal: Bool { false }
    public func provisioningData() -> ProvisioningData? { nil }
    public func resetProvisioning() async {}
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
