import Foundation
import XUtils

/// Describes the parts of Xcode.app retained by `xtool xcode install --slim`
/// and `xtool xcode prepare --slim`.
///
/// Slim copies of Xcode can't be repaired in place, so if a different version of
/// xtool needs other parts of Xcode, the user has to recreate them. To detect this,
/// slim copies record the ``version`` of the rules they were created with in
/// ``markerPath``, and xtool only accepts slim copies whose version matches exactly.
enum SlimXcode {
    /// Bump this whenever ``rules`` change.
    static let version = 1

    /// The name of the marker that identifies a slim copy, in Xcode.app/Contents.
    static let markerName = "xtool-slim.json"
    static let markerPath = "Contents/\(markerName)"

    struct Marker: Codable, Equatable {
        var version: Int
    }

    /// The marker in `app`, if it's a slim copy of Xcode.
    ///
    /// Unreadable markers are treated as version 0, which never matches.
    static func marker(app: URL) -> Marker? {
        guard let data = try? Data(contentsOf: app.appending(path: markerPath)) else { return nil }
        return (try? JSONDecoder().decode(Marker.self, from: data)) ?? Marker(version: 0)
    }

    static func writeMarker(_ marker: Marker = Marker(version: version), app: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // atomic: if the marker is hardlinked to another copy of Xcode, leave that copy alone
        try encoder.encode(marker).write(to: app.appending(path: markerPath), options: .atomic)
    }

    /// Throws if `app` is a slim copy of Xcode created by a different version of xtool.
    static func checkCompatible(app: URL, remedy: String) throws {
        guard let marker = marker(app: app), marker.version != version else { return }
        throw Console.Error("""
        '\(app.path)' is a slim copy of Xcode created by a different version of xtool, \
        so it might be missing files that this version needs. \(remedy)
        """)
    }

    enum Match: Equatable {
        /// The entry isn't retained.
        case none
        /// The entry and all of its descendants are retained.
        case all
        /// The entry is retained, but only some of its descendants are.
        case some
    }

    struct Rule: Sendable {
        /// The name of the entry this rule applies to. `nil` matches any name.
        var name: String?
        var keep = true
        /// Rules for the descendants of the entry. `nil` retains all descendants.
        var children: [Rule]?
    }

    /// Rules for the contents of Xcode.app. The first rule matching an entry applies.
    static let rules = makeRules(platforms: XcodePackageSDKDefaults.requiredPlatforms)
    static let allPlatformsRules = makeRules(platforms: XcodePackageSDKDefaults.allPlatforms)

    private static func makeRules(platforms: [String]) -> [Rule] {
        [
            keep("Contents", [
                keep(markerName),
                keep("Info.plist"),
                // read by XcodeInstallation.versionInfo
                keep("version.plist"),
                keep("Developer", [
                    keep("Toolchains/XcodeDefault.xctoolchain/usr/lib", [
                        keep("swift", [
                            any([
                                // these are only usable by the exact compiler in Xcode
                                drop("prebuilt-modules"),
                                any(),
                            ]),
                        ]),
                        keep("swift_static"),
                        keep("clang"),
                    ]),
                    keep("Platforms", platforms.map { platform in
                        keep("\(platform).platform", [
                            keep("Info.plist"),
                            // swift-build reads ProductBuildVersion from this
                            keep("version.plist"),
                            keep("Developer", [
                                keep("SDKs"),
                                keep("Library", [
                                    keep("Frameworks"),
                                    keep("PrivateFrameworks"),
                                ]),
                                keep("usr/lib"),
                            ]),
                        ])
                    }),
                ]),
            ]),
        ]
    }

    /// Determines whether the entry at `path` (relative to Xcode.app) is retained.
    static func match(_ path: some Sequence<String>, rules: [Rule] = Self.rules) -> Match {
        var rules = rules
        for component in path {
            guard let rule = rules.first(where: { $0.name == nil || $0.name == component }),
                  rule.keep
            else { return .none }
            guard let children = rule.children else { return .all }
            rules = children
        }
        return .some
    }

    /// Keeps the entry at `path`, which may contain slashes to describe nested entries.
    static func keep(_ path: String, _ children: [Rule]? = nil) -> Rule {
        let names = path.split(separator: "/").map(String.init)
        let innermost = Rule(name: names.last, children: children)
        return names.dropLast().reversed().reduce(innermost) { Rule(name: $1, children: [$0]) }
    }

    static func drop(_ name: String) -> Rule {
        Rule(name: name, keep: false)
    }

    static func any(_ children: [Rule]? = nil) -> Rule {
        Rule(name: nil, children: children)
    }
}
