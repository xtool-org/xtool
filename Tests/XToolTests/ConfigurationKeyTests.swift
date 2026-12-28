import Dependencies
import Testing
import XUtils

struct ConfigurationKeyTests {
    @Test
    func namesAreUnique() {
        let names = ConfigurationKey.all.map(\.name)
        #expect(Set(names).count == names.count)
    }

    @Test
    func typedReadsUseTheCommandEnvironment() {
        withDependencies {
            $0.rawCommandEnvironment = ProcessEnvironment(variables: ["XTL_SIGNPOST": "1"])
        } operation: {
            #expect(d.configuration[.signpost] == "1")
            #expect(d.configuration[.httpProxy] == nil)
        }
    }
}
