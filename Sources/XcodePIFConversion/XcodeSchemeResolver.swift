import Foundation
import XcodeProjects
import XPIF

/// Resolves schemes in an Xcode project or workspace to the targets in its PIF.
///
/// Unlike ``XcodePIFBuilder``, this doesn't hold the loaded projects, so it's cheap to keep around
/// along with the PIF. Schemes are read from disk each time they're resolved.
public struct XcodeSchemeResolver: Sendable, Equatable {
    struct Target: Sendable, Equatable {
        var objectID: String
        var name: String
        var guid: XPIF.GUID
    }

    /// The workspace and projects that schemes can be stored in.
    var containers: [URL]
    /// The targets of each project, keyed by project path.
    var targets: [String: [Target]]

    public func scheme(named name: String) throws -> XcodeScheme {
        try XcodeScheme(named: name, containers: containers)
    }

    /// Resolve both the project and the target identifier: target names and IDs can repeat across projects.
    public func targetGUID(for reference: XcodeScheme.TargetReference) throws -> XPIF.GUID {
        guard let targets = targets[reference.projectURL.path] else {
            throw ConversionError("Scheme references a project outside the workspace: \(reference.projectURL.path).")
        }
        let matches = targets.filter { target in
            if let objectID = reference.objectID, !objectID.isEmpty {
                return target.objectID == objectID
            }
            return target.name == reference.name
        }
        guard matches.count == 1, let target = matches.first else {
            throw ConversionError("Could not resolve scheme target '\(reference.name)' in \(reference.projectURL.path).")
        }
        return target.guid
    }
}

extension XcodePIFBuilder {
    public var schemeResolver: XcodeSchemeResolver {
        var targets: [String: [XcodeSchemeResolver.Target]] = [:]
        for project in projects.values {
            targets[project.projectURL.path, default: []] += project.project.targets.map { target in
                XcodeSchemeResolver.Target(
                    objectID: target.commonProperties.objectID.rawValue,
                    name: target.name,
                    guid: project.guid(target.commonProperties.objectID)
                )
            }
        }
        return XcodeSchemeResolver(containers: [workspaceURL] + projects.values.map(\.projectURL), targets: targets)
    }
}
