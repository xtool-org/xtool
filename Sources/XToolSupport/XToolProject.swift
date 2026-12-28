import XInputTracking
import Dependencies
import Foundation
import XUtils
import XPIF
import XSwiftPM

enum XToolProject {
    struct Base {
        let rootDirectory: URL
        let schema: PackSchema
    }

    struct SwiftPM {
        let base: Base
        let manifest: URL
    }

    struct Xcode {
        let base: Base
        /// The `.xcworkspace` or `.xcodeproj` to build.
        let container: URL
    }

    case swiftPM(SwiftPM)
    case xcode(Xcode)

    var base: Base {
        switch self {
        case .swiftPM(let swiftPM):
            return swiftPM.base
        case .xcode(let xcode):
            return xcode.base
        }
    }

    static func discover(start directory: URL) async throws -> XToolProject {
        // TODO: support running inside a child directory
        let configPath = directory.appendingPathComponent("xtool.yml")
        // Record this before reading it. If it's invalid, fixing it should trigger a reload. And if it
        // changes in the meantime, the project should look stale rather than up to date.
        d.inputRecorder?.recordProbe(configPath.path)
        d.inputRecorder?.recordContents(configPath.path)
        let hasSchema = FileManager.default.fileExists(atPath: configPath.path)

        let rootDirectory = configPath.deletingLastPathComponent()

        let schema: PackSchema = if hasSchema {
            try await PackSchema(url: configPath)
        } else {
            .default
        }
        let base = Base(rootDirectory: rootDirectory, schema: schema)
        let project = try await base.project()
        if !hasSchema {
            let defaultSchema: String
            switch project {
            case .swiftPM:
                d.out.print("""
                warning: Could not locate configuration file '\(configPath.path)'. Creating a default \
                configuration with 'com.example' organization ID.
                """)
                defaultSchema = """
                version: 1
                orgID: com.example
                """
            case .xcode:
                defaultSchema = """
                version: 1
                """
            }
            let data = Data((defaultSchema + "\n").utf8)
            try data.write(to: configPath)
            d.inputRecorder?.recordProbe(configPath.path, kind: .file)
            d.inputRecorder?.recordContents(configPath.path, data: data)
        }
        return project
    }

    func tryEnsureLSPConfig(quiet: Bool = false) async {
        let schema = base.schema
        await withDependencies {
            $0.workingDirectory = base.rootDirectory
        } operation: {
            await LSPConfig.tryEnsure(using: schema, quiet: quiet)
        }
    }

    /// Loads the project from disk.
    ///
    /// To also record the files the project was loaded from, use ``ProjectLoader``.
    func load() async throws -> ProjectSnapshot {
        switch self {
        case .swiftPM(let swiftPM):
            let dumped = try await SwiftPMBuildDescriber(project: swiftPM).describe()
            var sources = SourceMetadata(headers: SourceMetadata.headers(in: dumped.container))
            sources.merge(dumped.sources)
            return ProjectSnapshot(project: self, basePIF: dumped.container, schemes: .unsupported, sources: sources)
        case .xcode(let xcode):
            let (pif, builder, sources) = try await XcodeBuildDescriber(project: xcode).describe()
            return ProjectSnapshot(project: self, basePIF: pif, schemes: .xcode(builder.schemeResolver), sources: sources)
        }
    }

    static func derivedDataDirectory(projectDirectory: URL) -> URL {
        projectDirectory.appending(path: "xtool/.xtool-tmp/DerivedData")
    }
}

extension XToolProject.Base {
    fileprivate func project() async throws -> XToolProject {
        if let path = schema.project {
            let directory = URL(fileURLWithPath: rootDirectory.path, isDirectory: true)
            let url = URL(fileURLWithPath: path, relativeTo: directory).standardizedFileURL
            d.inputRecorder?.recordProbe(url.path)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw Console.Error("xtool.yml: Could not find project '\(path)'.")
            }
            if url.lastPathComponent == "Package.swift" {
                return .swiftPM(.init(base: self, manifest: url))
            } else {
                return .xcode(.init(base: self, container: url))
            }
        }

        let listing = Result {
            try FileManager.default.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil)
        }
        d.inputRecorder?.recordListing(
            rootDirectory.path, filter: .projectContainers, entries: try? listing.get().map(\.lastPathComponent)
        )
        let contents = try listing.get()

        let workspaces = contents.filter { $0.pathExtension == "xcworkspace" }
        switch workspaces.count {
        case 0:
            break
        case 1:
            return .xcode(.init(base: self, container: workspaces[0]))
        default:
            throw Console.Error("Found multiple Xcode workspaces in this directory.")
        }

        let projects = contents.filter { $0.pathExtension == "xcodeproj" }
        switch projects.count {
        case 0:
            break
        case 1:
            return .xcode(.init(base: self, container: projects[0]))
        default:
            throw Console.Error("Found multiple Xcode projects in this directory.")
        }

        if let manifest = contents.first(where: {
            let name = $0.lastPathComponent
            return name == "Package.swift" || (name.hasPrefix("Package@") && name.hasSuffix(".swift"))
        }) {
            return .swiftPM(.init(base: self, manifest: manifest))
        }

        throw Console.Error("Could not find Package.swift, an Xcode workspace, or an Xcode project in this directory.")
    }
}

/// Includes anything that could change which kind of project a directory contains.
struct ProjectContainerFilter: ListingFilter {
    func includes(_ name: String) -> Bool {
        PackageManifestFilter().includes(name) || name.hasSuffix(".xcodeproj") || name.hasSuffix(".xcworkspace")
    }
}

extension ListingFilter where Self == ProjectContainerFilter {
    /// Anything that could change which kind of project a directory contains.
    static var projectContainers: Self { Self() }
}
