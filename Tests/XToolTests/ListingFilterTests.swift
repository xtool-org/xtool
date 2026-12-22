import CustomDump
import Testing
import XInputTracking
import XSwiftPM
@testable import XcodePIFConversion
@testable import XToolSupport

struct ListingFilterTests {
    @Test(arguments: [
        (.visible, ["App.swift", "App.swift~", "App.xcodeproj", "App.xcworkspace", "Package.swift", "Package@swift-6.0.swift"]),
        (.synchronizedFolder, ["App.swift", "App.xcodeproj", "App.xcworkspace", "Package.swift", "Package@swift-6.0.swift"]),
        (.packageManifests, ["Package.swift", "Package@swift-6.0.swift"]),
        (.projectContainers, ["App.xcodeproj", "App.xcworkspace", "Package.swift", "Package@swift-6.0.swift"]),
    ] as [(any ListingFilter, [String])])
    func includesRelevantEntries(filter: any ListingFilter, expected: [String]) {
        let names = [
            ".hidden", "App.swift", "App.swift~", "App.xcodeproj", "App.xcworkspace", "Package.swift", "Package@swift-6.0.swift",
        ]
        expectNoDifference(names.filter { filter.includes($0) }, expected)
    }

    @Test
    func listingsOfADirectoryAreDistinguishedByFilter() {
        let recorder = InputRecorder()
        recorder.recordListing("/project", filter: .visible, entries: ["Sources"])
        recorder.recordListing("/project", filter: .packageManifests, entries: ["Package.swift"])
        recorder.recordListing("/project", filter: .visible, entries: ["Sources", "Tests"])

        let listings = recorder.inputs.listings
        #expect(listings.count == 2)
        #expect(listings[.init(path: "/project", filter: .visible)] == ["Sources", "Tests"])
        #expect(listings[.init(path: "/project", filter: .packageManifests)] == ["Package.swift"])
    }
}
