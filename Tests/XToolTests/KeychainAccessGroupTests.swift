import Testing
@testable import XKit

private let teamID = "ABCDE12345"
private let identityID = "1a2b3c4d-0000-0000-0000-000000000000"

@Test(arguments: [
    "$(AppIdentifierPrefix)com.example.shared",
    "$(TeamIdentifierPrefix)com.example.shared",
    "ZZZZZ99999.com.example.shared",
    "com.example.shared",
    "XTL-1A2B3C4D.com.example.shared",
])
func declaredKeychainGroupGetsTeamAndXToolPrefix(declared: String) {
    #expect(
        ProvisioningIdentifiers.keychainGroup(fromDeclared: declared, teamID: teamID, identityID: identityID)
            == "ABCDE12345.XTL-1A2B3C4D.com.example.shared"
    )
}

@Test func appAndExtensionShareTheirDeclaredGroup() {
    let app = ProvisioningIdentifiers.keychainGroup(
        fromDeclared: "$(AppIdentifierPrefix)com.example.shared", teamID: teamID, identityID: identityID
    )
    let widget = ProvisioningIdentifiers.keychainGroup(
        fromDeclared: "ZZZZZ99999.com.example.shared", teamID: teamID, identityID: identityID
    )
    #expect(app == widget)
}

@Test func wildcardKeychainGroupKeepsItsName() {
    #expect(
        ProvisioningIdentifiers.keychainGroup(fromDeclared: "$(AppIdentifierPrefix)*", teamID: teamID, identityID: identityID)
            == "ABCDE12345.*"
    )
}

@Test func lowercaseFirstComponentIsNotATeamID() {
    #expect(
        ProvisioningIdentifiers.keychainGroup(fromDeclared: "comexample1.shared", teamID: teamID, identityID: identityID)
            == "ABCDE12345.XTL-1A2B3C4D.comexample1.shared"
    )
}

@Test func groupNameAfterAPrefixVariableKeepsATeamIDLikeComponent() {
    let variable = ProvisioningIdentifiers.keychainGroup(
        fromDeclared: "$(AppIdentifierPrefix)ABCDEFGHIJ.shared", teamID: teamID, identityID: identityID
    )
    let literal = ProvisioningIdentifiers.keychainGroup(
        fromDeclared: "ZZZZZ99999.ABCDEFGHIJ.shared", teamID: teamID, identityID: identityID
    )
    #expect(variable == "ABCDE12345.XTL-1A2B3C4D.ABCDEFGHIJ.shared")
    #expect(variable == literal)
}

@Test func wildcardFirstKeepsTheAppsOwnGroupAsDefault() {
    let appGroup = "ABCDE12345.XTL-1A2B3C4D.com.example.app"
    #expect(
        ProvisioningIdentifiers.keychainGroups(
            fromDeclared: ["$(AppIdentifierPrefix)*", "$(AppIdentifierPrefix)com.example.shared"],
            appGroup: appGroup, teamID: teamID, identityID: identityID
        ) == [appGroup, "ABCDE12345.*", "ABCDE12345.XTL-1A2B3C4D.com.example.shared"]
    )
}

@Test func namedGroupFirstStaysTheDefault() {
    #expect(
        ProvisioningIdentifiers.keychainGroups(
            fromDeclared: ["$(AppIdentifierPrefix)com.example.shared", "$(AppIdentifierPrefix)*"],
            appGroup: "ABCDE12345.XTL-1A2B3C4D.com.example.app", teamID: teamID, identityID: identityID
        ) == ["ABCDE12345.XTL-1A2B3C4D.com.example.shared", "ABCDE12345.*"]
    )
}
