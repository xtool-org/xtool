import Foundation
import Testing
@testable import XKit

struct DeviceSerialNumberTests {
    @Test func randomSerialsLookLikeMacSerials() {
        for _ in 0..<100 {
            let serial = DeviceSerialNumber.random()
            #expect(serial.hasPrefix("C02"))
            #expect(DeviceSerialNumber.isValid(serial))
        }
    }

    @Test func randomSerialsDiffer() {
        let serials = Set((0..<50).map { _ in DeviceSerialNumber.random() })
        #expect(serials.count == 50)
    }

    @Test func rejectsBadSerials() {
        #expect(!DeviceSerialNumber.isValid(""))
        #expect(!DeviceSerialNumber.isValid("C0200000000"))
        #expect(!DeviceSerialNumber.isValid("c02000010000"))
        #expect(!DeviceSerialNumber.isValid("C020000I0000"))
    }

    @Test func deviceInfoSendsItsSerial() {
        let info = DeviceInfo(deviceID: "d", clientInfo: "c", akdUserAgent: "a", serialNumber: "C02ABCDEFGH1")
        #expect(info.dictionary[DeviceInfo.serialNumberKey] == "C02ABCDEFGH1")
    }

    @Test func fallbackIsNotAllZeros() {
        #expect(DeviceSerialNumber.fallback != "C02000000000")
        #expect(DeviceSerialNumber.isValid(DeviceSerialNumber.fallback))
    }
}
