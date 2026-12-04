import Foundation
import Testing
@testable import XKit

private let healthKitPlist = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.developer.healthkit</key>
    <true/>
    <key>com.apple.developer.healthkit.background-delivery</key>
    <true/>
</dict>
</plist>
"""

@Test func healthKitBackgroundDeliverySurvivesFreeTeamFiltering() throws {
    let entitlements = try PropertyListDecoder().decode(
        Entitlements.self,
        from: Data(healthKitPlist.utf8)
    )

    // the same filter DeveloperServicesAddAppOperation applies on free teams
    let filtered = try entitlements.entitlements().filter { $0.anyCapability?.isFree != false }
    let encoded = try PropertyListEncoder().encode(Entitlements(entitlements: filtered))
    let dictionary = try #require(
        PropertyListSerialization.propertyList(from: encoded, format: nil) as? [String: Any]
    )

    #expect(dictionary["com.apple.developer.healthkit"] as? Bool == true)
    #expect(dictionary["com.apple.developer.healthkit.background-delivery"] as? Bool == true)
}

@Test func healthKitBackgroundDeliveryIsNotRegisteredAsACapability() throws {
    let entitlements = try PropertyListDecoder().decode(
        Entitlements.self,
        from: Data(healthKitPlist.utf8)
    )
    let backgroundDelivery = try #require(
        entitlements.entitlements().compactMap { $0 as? HealthKitBackgroundDeliveryEntitlement }.first
    )

    #expect(backgroundDelivery.rawValue)
    #expect(backgroundDelivery.anyCapability == nil)
}
