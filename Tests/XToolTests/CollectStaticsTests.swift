import Testing
import XUtils

@CollectStatics
struct Unconditional: Equatable {
    var name: String

    static let first = Self(name: "first")
    static let second: Unconditional = .init(name: "second")
    static let unrelated = 1
    static var computed: Self { Self(name: "computed") }
}

@CollectStatics
struct Conditional: Equatable {
    var name: String

    static let first = Self(name: "first")
    #if os(macOS)
    static let platform = Self(name: "macOS")
    #elseif os(Linux)
    static let platform = Self(name: "Linux")
    static let linuxOnly = Self(name: "linuxOnly")
    #else
    static let other = Self(name: "other")
    #endif
    #if !NEVER_DEFINED
    static let outer = Self(name: "outer")
    #if NEVER_DEFINED
    static let missing = Self(name: "missing")
    #else
    static let nested = Self(name: "nested")
    #endif
    #endif
    #if NEVER_DEFINED
    static let unrelated = 1
    #endif
    static let last = Self(name: "last")
}

struct CollectStaticsTests {
    @Test
    func listsStoredPropertiesOfTheType() {
        #expect(Unconditional.all == [.first, .second])
    }

    @Test
    func respectsConditions() {
        #if os(macOS)
        let platform = ["macOS"]
        #else
        let platform = ["Linux", "linuxOnly"]
        #endif
        #expect(Conditional.all.map(\.name) == ["first"] + platform + ["outer", "nested", "last"])
    }
}
