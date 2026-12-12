import Foundation
import Testing
@testable import XKit

@Suite
struct TwoFactorAlertParsingTests {
    @Test func parsesAlertFromIssue283Fixture() {
        let xml = """
        <xmlui action="showModal">
          <alert title="No Trusted Phone Numbers" message="You do not have any trusted phone numbers \
        associated with your Apple Account. You can add a trusted phone number by verifying your identity.">
            <button name="ak-button" ak-action="cancel"></button>
            <button httpMethod="GET" url="https://gsa.apple.com/iforgot/phone/add"></button>
          </alert>
        </xmlui>
        """
        let alert = BuddyMLAlertParser.parse(Data(xml.utf8))
        #expect(alert?.title == "No Trusted Phone Numbers")
        #expect(alert?.message.hasPrefix("You do not have any trusted phone numbers") == true)
    }

    @Test func returnsNilForBuddyMLWithoutAlert() {
        let data = Data("<xmlui action=\"showModal\"></xmlui>".utf8)
        #expect(BuddyMLAlertParser.parse(data) == nil)
    }

    @Test func returnsNilForEmptyData() {
        #expect(BuddyMLAlertParser.parse(Data()) == nil)
    }

    @Test func returnsNilForMalformedXML() {
        let data = Data("not xml at all <<<".utf8)
        #expect(BuddyMLAlertParser.parse(data) == nil)
    }

    @Test func stopsAtFirstAlert() {
        let xml = """
        <xmlui>
          <alert title="First" message="first-message"/>
          <alert title="Second" message="second-message"/>
        </xmlui>
        """
        let alert = BuddyMLAlertParser.parse(Data(xml.utf8))
        #expect(alert?.title == "First")
        #expect(alert?.message == "first-message")
    }

    @Test func authenticationDecodersRejectAlert() {
        let data = Data("""
        <xmlui action="showModal">
          <alert title="Verification Failed" message="The verification code is incorrect."/>
        </xmlui>
        """.utf8)
        let decoders: [(String, (Data) throws -> Void)] = [
            ("trusted device", { try GrandSlamTrustedDeviceRequest.Decoder.decode(data: $0) }),
            ("secondary auth", { try GrandSlamSecondaryAuthRequest.Decoder.decode(data: $0) }),
            ("SMS auth", { try GrandSlamSMSAuthRequest.Decoder.decode(data: $0) }),
            ("SMS validation", { try GrandSlamValidateSMSRequest.Decoder.decode(data: $0) }),
        ]
        for (name, decode) in decoders {
            do {
                try decode(data)
                Issue.record("\(name) decoder accepted an alert response")
            } catch let error as GrandSlamTwoFactorAuthenticateOperation.Error {
                guard case .smsRejected(let title, let message) = error else {
                    Issue.record("\(name) decoder threw unexpected error: \(error)")
                    continue
                }
                #expect(title == "Verification Failed")
                #expect(message == "The verification code is incorrect.")
            } catch {
                Issue.record("\(name) decoder threw unexpected error: \(error)")
            }
        }
    }
}
