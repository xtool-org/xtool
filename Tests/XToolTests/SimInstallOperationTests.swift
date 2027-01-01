#if os(macOS)
import Dependencies
import Foundation
import Testing
import XUtils
@testable import XToolSupport

struct SimInstallOperationTests {
    @Test(.dependencies {
        $0.rawCommandEnvironment = ProcessEnvironment(variables: [
            "SIMCTL_CHILD_FOO": "bar",
            "SIMCTL_CHILD_EMPTY": "",
            "FOO": "not for the app",
            "PATH": "/shell/bin",
        ])
    })
    func forwardsTheClientsVariablesToTheApp() {
        let operation = SimInstallOperation(path: URL(filePath: "/App.app"), bundleID: "org.example.App", console: true)
        #expect(operation.launchEnvironment == ["SIMCTL_CHILD_FOO": "bar", "SIMCTL_CHILD_EMPTY": ""])
    }
}
#endif
