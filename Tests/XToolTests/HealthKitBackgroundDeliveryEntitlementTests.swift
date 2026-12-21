import Foundation
import Testing
@testable import XKit

private func makeHealthKitEntitlements() throws -> Entitlements {
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <plist version="1.0">
    <dict>
        <key>com.apple.developer.healthkit</key>
        <true/>
        <key>com.apple.developer.healthkit.background-delivery</key>
        <true/>
    </dict>
    </plist>
    """

    return try PropertyListDecoder().decode(
        Entitlements.self,
        from: Data(plist.utf8)
    )
}

@Test
func healthKitBackgroundDeliveryEntitlementHasNoDeveloperCapability() throws {
    let entitlements = try makeHealthKitEntitlements()
    let decoded = try entitlements.entitlements()

    let backgroundDelivery = try #require(
        decoded.compactMap {
            $0 as? HealthKitBackgroundDeliveryEntitlement
        }.first
    )

    #expect(backgroundDelivery.rawValue)
    #expect(backgroundDelivery.anyCapability == nil)

    let healthKit = try #require(
        decoded.compactMap {
            $0 as? HealthKitEntitlement
        }.first
    )

    #expect(healthKit.rawValue)
    #expect(healthKit.anyCapability?.isFree == true)
}

@Test
func healthKitBackgroundDeliveryEntitlementSurvivesFreeTeamFiltering() throws {
    let entitlements = try makeHealthKitEntitlements()
    let decoded = try entitlements.entitlements()

    let filtered = decoded.filter {
        $0.anyCapability?.isFree != false
    }

    let reconstructed = try Entitlements(entitlements: filtered)
    let remaining = try reconstructed.entitlements()

    let backgroundDelivery = try #require(
        remaining.compactMap {
            $0 as? HealthKitBackgroundDeliveryEntitlement
        }.first
    )

    #expect(backgroundDelivery.rawValue)

    let healthKit = try #require(
        remaining.compactMap {
            $0 as? HealthKitEntitlement
        }.first
    )

    #expect(healthKit.rawValue)

    let encoded = try PropertyListEncoder().encode(reconstructed)
    let dictionary = try #require(
        PropertyListSerialization.propertyList(
            from: encoded,
            format: nil
        ) as? [String: Any]
    )

    #expect(
        dictionary[HealthKitBackgroundDeliveryEntitlement.identifier] as? Bool == true
    )
    #expect(
        dictionary[HealthKitEntitlement.identifier] as? Bool == true
    )
}
