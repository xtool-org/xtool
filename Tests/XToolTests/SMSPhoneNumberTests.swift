import Foundation
import Testing
@testable import XKit

struct TwoFactorPhoneNumberSelectionTests {
    @Test(arguments: [
        (#"{"success":0,"trustedPhoneNumbers":[{"nonFTEU":true,"pushMode":"sms","id":2}],"mode":"sms"}"#, 2),
        (#"{"trustedPhoneNumbers":[{"pushMode":"voice","id":3},{"pushMode":"sms","id":4}]}"#, 4),
        (#"{"trustedPhoneNumbers":[{"id":5}]}"#, 5),
    ])
    func picksTrustedNumber(body: String, expected: Int) {
        #expect(GrandSlamTwoFactorAuthenticateOperation.smsPhoneNumberID(in: body) == expected)
    }

    @Test(arguments: [nil, "", "not json", #"{"trustedPhoneNumbers":[]}"#, #"{"success":0}"#])
    func noTrustedNumber(body: String?) {
        #expect(GrandSlamTwoFactorAuthenticateOperation.smsPhoneNumberID(in: body) == nil)
    }

    @Test func trustedPhoneNumbersPrefersSMS() throws {
        let data = Data(
            #"{"trustedPhoneNumbers":[{"pushMode":"voice","id":3},{"pushMode":"sms","id":4}]}"#.utf8
        )
        let ids = try GrandSlamTrustedPhoneNumbersRequest.Decoder.decode(data: data)
        #expect(ids == [4, 3])
    }
}
