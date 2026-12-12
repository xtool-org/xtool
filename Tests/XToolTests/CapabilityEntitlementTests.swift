import Foundation
import Testing
@testable import XKit

struct CapabilityEntitlementTests {
    @Test(arguments: [PropertyListSerialization.PropertyListFormat.xml, .binary])
    func networkExtensionMapsToDeveloperCapability(format: PropertyListSerialization.PropertyListFormat) throws {
        let kinds = ["packet-tunnel-provider", "app-proxy-provider"]
        let entitlements = try decode([NetworkExtensionEntitlement.identifier: kinds], format: format)
        let networkExtension = try #require(
            entitlements.entitlements().compactMap { $0 as? NetworkExtensionEntitlement }.first
        )

        #expect(networkExtension.rawValue == kinds)
        #expect(networkExtension.capability.capabilityType.value1 == .networkExtensions)
        #expect(networkExtension.capability.settings == nil)
        #expect(!networkExtension.capability.isFree)
        let encoded = try encode(entitlements)
        #expect(encoded[NetworkExtensionEntitlement.identifier] as? [String] == kinds)

        let constructed = try Entitlements(entitlements: [NetworkExtensionEntitlement(rawValue: kinds)])
        #expect(try encode(constructed)[NetworkExtensionEntitlement.identifier] as? [String] == kinds)
    }

    @Test(arguments: [
        (DataProtectionEntitlement.complete, "COMPLETE_PROTECTION"),
        (.unlessOpen, "PROTECTED_UNLESS_OPEN"),
        (.untilFirstAuth, "PROTECTED_UNTIL_FIRST_USER_AUTH"),
    ], [PropertyListSerialization.PropertyListFormat.xml, .binary])
    func dataProtectionMapsToDeveloperCapability(
        protection: (DataProtectionEntitlement, String),
        format: PropertyListSerialization.PropertyListFormat
    ) throws {
        let (expected, option) = protection
        let entitlements = try decode([DataProtectionEntitlement.identifier: expected.rawValue], format: format)
        let dataProtection = try #require(
            entitlements.entitlements().compactMap { $0 as? DataProtectionEntitlement }.first
        )

        #expect(dataProtection == expected)
        #expect(dataProtection.capability.capabilityType.value1 == .dataProtection)
        #expect(dataProtection.capability.isFree)
        let settings = try #require(dataProtection.capability.settings)
        #expect(settings.count == 1)
        #expect(settings.first?.key?.value1 == .dataProtectionPermissionLevel)
        #expect(settings.first?.options?.count == 1)
        #expect(settings.first?.options?.first?.key?.value1?.rawValue == option)
        #expect(try encode(entitlements)[DataProtectionEntitlement.identifier] as? String == expected.rawValue)
    }

    @Test func freeTeamFilteringKeepsDataProtectionAndRemovesNetworkExtensions() throws {
        let entitlements = try decode([
            NetworkExtensionEntitlement.identifier: ["packet-tunnel-provider"],
            DataProtectionEntitlement.identifier: DataProtectionEntitlement.complete.rawValue,
        ], format: .xml)
        let filtered = try entitlements.entitlements().filter { $0.anyCapability?.isFree != false }
        let encoded = try encode(Entitlements(entitlements: filtered))

        #expect(encoded[NetworkExtensionEntitlement.identifier] == nil)
        #expect(encoded[DataProtectionEntitlement.identifier] as? String == DataProtectionEntitlement.complete.rawValue)
    }

    private func decode(
        _ dictionary: [String: Any],
        format: PropertyListSerialization.PropertyListFormat
    ) throws -> Entitlements {
        let data = try PropertyListSerialization.data(fromPropertyList: dictionary, format: format, options: 0)
        return try PropertyListDecoder().decode(Entitlements.self, from: data)
    }

    private func encode(_ entitlements: Entitlements) throws -> [String: Any] {
        let data = try PropertyListEncoder().encode(entitlements)
        return try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }
}
