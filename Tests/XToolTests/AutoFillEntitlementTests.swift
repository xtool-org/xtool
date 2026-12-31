import Foundation
import Testing
@testable import XKit

@Test func autoFillCredentialProviderMapsToDeveloperCapability() throws {
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>com.apple.developer.authentication-services.autofill-credential-provider</key>
        <true/>
    </dict>
    </plist>
    """

    let entitlements = try PropertyListDecoder().decode(
        Entitlements.self,
        from: Data(plist.utf8)
    )
    let autoFill = try #require(
        entitlements.entitlements().compactMap { $0 as? AutoFillCredentialProviderEntitlement }.first
    )

    #expect(autoFill.rawValue)
    #expect(autoFill.capability.capabilityType.value1 == .autofillCredentialProvider)
    #expect(autoFill.capability.settings == nil)
    #expect(!autoFill.capability.isFree)

    let encoded = try PropertyListEncoder().encode(entitlements)
    let dictionary = try #require(
        PropertyListSerialization.propertyList(from: encoded, format: nil) as? [String: Any]
    )
    #expect(dictionary[AutoFillCredentialProviderEntitlement.identifier] as? Bool == true)
}
