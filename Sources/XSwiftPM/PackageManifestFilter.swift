import XInputTracking

/// Includes SwiftPM package manifests (`Package.swift` and `Package@swift-*.swift`).
package struct PackageManifestFilter: ListingFilter {
    package init() {}

    package func includes(_ name: String) -> Bool {
        name == "Package.swift" || (name.hasPrefix("Package@") && name.hasSuffix(".swift"))
    }
}

extension ListingFilter where Self == PackageManifestFilter {
    /// SwiftPM package manifests (`Package.swift` and `Package@swift-*.swift`).
    package static var packageManifests: Self { Self() }
}
