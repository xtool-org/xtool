import XInputTracking
import Foundation
import SwiftBuild
import XcodePIFConversion
import XPIF

/// Source files that belong to targets, but that the PIF doesn't list as such.
struct SourceMetadata: Sendable {
    /// Header files, keyed by target GUID.
    var headers: [String: Set<URL>] = [:]
    /// DocC catalogs, keyed by target GUID.
    var doccCatalogs: [String: Set<URL>] = [:]

    mutating func merge(_ other: SourceMetadata) {
        headers.merge(other.headers) { $0.union($1) }
        doccCatalogs.merge(other.doccCatalogs) { $0.union($1) }
    }

    /// The headers in `pif`'s header build phases, keyed by target GUID.
    static func headers(in pif: XPIF.Container) -> [String: Set<URL>] {
        var result: [String: Set<URL>] = [:]
        for project in pif.workspace.projects {
            var files: [XPIF.GUID: URL] = [:]
            func collect(_ reference: XPIF.Reference, parent: URL) {
                let common: XPIF.ReferenceCommon
                switch reference {
                case .file(let file): common = file.common
                case .group(let group): common = group.common
                }
                let base: URL
                switch common.pathBase {
                case .absolute: base = URL(filePath: "/")
                case .groupDir: base = parent
                case .buildSetting("SOURCE_ROOT"): base = URL(filePath: project.projectDir)
                case .buildSetting: return
                }
                let url = base.appending(path: common.path)
                switch reference {
                case .file: files[common.id] = url
                case .group(let group): group.subitems.forEach { collect($0, parent: url) }
                }
            }
            collect(.group(project.mainGroup), parent: URL(filePath: project.projectDir))
            for target in project.targets {
                for phase in target.common.buildPhases {
                    guard case .headers(let phase) = phase else { continue }
                    for file in phase.common.files {
                        guard case .reference(let id) = file.ref, let url = files[id] else { continue }
                        result[target.id.value, default: []].insert(url)
                    }
                }
            }
        }
        return result
    }
}

/// A project as loaded from disk.
///
/// Snapshots are immutable: changes to the project on disk produce a new snapshot.
struct ProjectSnapshot: Sendable {
    enum Schemes: Sendable {
        case unsupported
        case xcode(XcodeSchemeResolver)
    }

    let project: XToolProject
    /// The project's PIF, before any adjustments that depend on the build service.
    ///
    /// Use ``pif(hostInfo:)`` to get the PIF to send to Swift Build.
    let basePIF: XPIF.Container
    let schemes: Schemes
    var sources = SourceMetadata()
    /// Increases with each snapshot of a project that ``ProjectModel`` loads.
    var generation = 0
    /// The files that the snapshot was loaded from.
    ///
    /// If any of them change, the snapshot is stale.
    var inputs = RecordedInputs()

    var directory: URL { project.base.rootDirectory }

    /// The PIF to send to Swift Build.
    ///
    /// - Parameter hostInfo: The build service's target info for the *host* triple,
    ///   which determines where host tools (e.g. those used by build tool plugins) are built.
    func pif(hostInfo: SWBBuildTargetInfo) -> XPIF.Container {
        basePIF.relocatingPluginTools(hostSuffix: hostInfo.buildProductsDirectorySuffix)
    }
}

enum BuildConfiguration: String, CaseIterable, Sendable, Codable {
    case debug
    case release

    var swiftBuildValue: String {
        switch self {
        case .debug: "Debug"
        case .release: "Release"
        }
    }
}
