import XCLIUtils
import XPIF

/// The part of a project that an operation covers.
///
/// This is the build-time counterpart to ``ConfiguredBuild/Parameters``: parameters are chosen
/// once when a build is configured, while each operation on a configured build chooses its own
/// scope. Targets are resolved against the current snapshot each time a scope is used, since the
/// schemes and xtool.yml they refer to can change between operations.
struct BuildScope: Hashable, Sendable, Codable {
    enum Targets: Hashable, Sendable, Codable {
        /// The scheme in xtool.yml if it has one, otherwise the project's sole application.
        case automatic
        /// The targets that the named Xcode scheme builds and runs.
        case scheme(String)
        /// Every target in the project, with no application.
        case all
    }

    var targets: Targets = .automatic
    var configuration: BuildConfiguration
    var triple: String

    /// The targets that a scope covers in a particular snapshot.
    struct ResolvedTargets: Equatable, Sendable {
        /// The application that the targets produce, if the scope has one.
        var application: XPIF.GUID?
        var buildTargets: [XPIF.GUID]
        var buildImplicitDependencies: Bool
        /// The build configuration name selected by the scheme, if any.
        var configurationName: String?
    }

    func resolveTargets(in snapshot: ProjectSnapshot) throws -> ResolvedTargets {
        switch targets {
        case .automatic:
            if let scheme = snapshot.project.base.schema.scheme {
                return try Self.resolve(scheme: scheme, configuration: configuration, in: snapshot)
            }
            let app = try Self.soleApplication(in: snapshot)
            if case .xcode = snapshot.schemes {
                try XcodeBuildDescriber.validateConfiguration(
                    configuration.swiftBuildValue, for: [app], in: snapshot.basePIF.workspace
                )
            }
            return ResolvedTargets(application: app, buildTargets: [app], buildImplicitDependencies: true)
        case .scheme(let scheme):
            return try Self.resolve(scheme: scheme, configuration: configuration, in: snapshot)
        case .all:
            return ResolvedTargets(
                application: nil,
                buildTargets: [XPIF.Workspace.umbrellaTargetGUID],
                buildImplicitDependencies: false
            )
        }
    }

    private static func resolve(
        scheme: String, configuration: BuildConfiguration, in snapshot: ProjectSnapshot
    ) throws -> ResolvedTargets {
        switch snapshot.schemes {
        case .unsupported:
            throw Console.Error("Scheme selection requires an Xcode project or workspace.")
        case .xcode(let schemes):
            return try XcodeBuildDescriber.resolve(
                scheme: scheme, schemes: schemes, workspace: snapshot.basePIF.workspace, configuration: configuration
            )
        }
    }

    private static func soleApplication(in snapshot: ProjectSnapshot) throws -> XPIF.GUID {
        let apps = snapshot.basePIF.workspace.projects.flatMap(\.targets).compactMap { base -> XPIF.Target? in
            guard case let .target(target) = base, target.productType == .application else { return nil }
            return target
        }
        guard apps.count == 1, let app = apps.first else {
            throw Console.Error("""
                Expected one application target in Xcode project or workspace, found \(apps.count). \
                Select an application with --scheme or 'scheme' in xtool.yml.
                """)
        }
        return app.id
    }
}
