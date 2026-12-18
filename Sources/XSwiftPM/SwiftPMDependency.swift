internal import Basics
internal import PackageModel
internal import struct TSCUtility.Version
import Foundation
import XUtils

/// A package dependency, as declared by e.g. an Xcode project.
package struct SwiftPMDependency: Hashable, Sendable {
    package enum Location: Hashable, Sendable {
        /// A local package at an absolute path.
        case local(path: String)
        case remote(url: String, requirement: Requirement)
    }

    package enum Requirement: Hashable, Sendable {
        case exact(String)
        /// `lowerBound..<upperBound`
        case range(String, String)
        case upToNextMinor(from: String)
        case upToNextMajor(from: String)
        case branch(String)
        case revision(String)
    }

    package var location: Location
    /// The enabled traits. If empty, the package's default traits are enabled.
    package var traits: Set<String>

    package init(location: Location, traits: Set<String>) {
        self.location = location
        self.traits = traits
    }

    func packageDependency() throws -> PackageDependency {
        // like PackageDescription, enable the default traits unless others are specified.
        let traits = Set((self.traits.isEmpty ? ["default"] : self.traits).map {
            PackageDependency.Trait(stringLiteral: $0)
        })
        switch location {
        case .local(let path):
            let path = try Basics.AbsolutePath(validating: path)
            return .fileSystem(
                identity: PackageIdentity(path: path),
                nameForTargetDependencyResolutionOnly: nil,
                path: path,
                productFilter: .everything,
                traits: traits
            )
        case .remote(let url, let requirement):
            let url = SourceControlURL(url)
            return .remoteSourceControl(
                identity: PackageIdentity(url: url),
                nameForTargetDependencyResolutionOnly: nil,
                url: url,
                requirement: try requirement.sourceControlRequirement(),
                productFilter: .everything,
                traits: traits,
                registryIdentity: nil
            )
        }
    }
}

extension SwiftPMDependency.Requirement {
    fileprivate func sourceControlRequirement() throws -> PackageDependency.SourceControl.Requirement {
        func version(_ string: String) throws -> Version {
            guard let version = Version(string) else {
                throw Console.Error("Invalid package version '\(string)'.")
            }
            return version
        }
        switch self {
        case .exact(let value):
            return .exact(try version(value))
        case .range(let lower, let upper):
            let (lower, upper) = (try version(lower), try version(upper))
            guard lower < upper else { throw Console.Error("Invalid package version range '\(lower)..<\(upper)'.") }
            return .range(lower..<upper)
        case .upToNextMinor(let value):
            let lower = try version(value)
            return .range(lower..<Version(lower.major, lower.minor + 1, 0))
        case .upToNextMajor(let value):
            let lower = try version(value)
            return .range(lower..<Version(lower.major + 1, 0, 0))
        case .branch(let value):
            return .branch(value)
        case .revision(let value):
            return .revision(value)
        }
    }
}
