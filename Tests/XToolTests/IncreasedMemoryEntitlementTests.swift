import Foundation
import Testing
@testable import XKit

@Test func increasedMemoryLimitMapsToFreeDeveloperCapability() throws {
    let key = "com.apple.developer.kernel.increased-memory-limit"
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>\(key)</key>
        <true/>
    </dict>
    </plist>
    """

    let decoded = try PropertyListDecoder().decode(Entitlements.self, from: Data(plist.utf8))
    // The same filter that free teams go through.
    let kept = try decoded.entitlements().filter { $0.anyCapability?.isFree != false }

    let capabilities = kept.compactMap(\.anyCapability)
    #expect(capabilities.map(\.capabilityType.value2) == ["INCREASED_MEMORY_LIMIT"])
    #expect(capabilities.allSatisfy { $0.isFree && $0.settings == nil })

    let encoded = try PropertyListEncoder().encode(Entitlements(entitlements: kept))
    let dictionary = try #require(
        PropertyListSerialization.propertyList(from: encoded, format: nil) as? [String: Any]
    )
    #expect(dictionary[key] as? Bool == true)
}
