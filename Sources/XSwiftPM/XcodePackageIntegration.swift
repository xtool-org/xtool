internal import PackageGraph
internal import PackageModel
internal import SwiftBuild
internal import SwiftBuildSupport

/// Configures package PIFs the way Xcode's package integration does.
///
/// Xcode drives libSwiftPM with its own `PackagePIFBuilder.BuildDelegate`, which supplies
/// information from the installed SDKs and the workspace.
package struct XcodePackageIntegration: Sendable {
    /// Paths of local packages that belong to the workspace. Xcode treats these as root packages.
    package var rootPackagePaths: Set<String>
    /// The device families supported by the installed SDKs.
    package var deviceFamilies: Set<Int>
    /// The SDKs' version maps, keyed by name. For example, `versionMaps["iOS_tvOS"]` maps iOS
    /// versions to their corresponding tvOS versions.
    package var versionMaps: [String: [String: String]]

    package init(rootPackagePaths: Set<String>, deviceFamilies: Set<Int>, versionMaps: [String: [String: String]]) {
        self.rootPackagePaths = rootPackagePaths
        self.deviceFamilies = deviceFamilies
        self.versionMaps = versionMaps
    }
}

/// Mirrors SwiftPM's default delegate except where Xcode's package integration differs.
final class XcodePackagePIFBuilderDelegate: PackagePIFBuilder.BuildDelegate {
    private let package: ResolvedPackage
    private let xcode: XcodePackageIntegration

    init(package: ResolvedPackage, xcode: XcodePackageIntegration) {
        self.package = package
        self.xcode = xcode
    }

    var isRootPackage: Bool {
        package.manifest.packageKind.isRoot || xcode.rootPackagePaths.contains(package.path.pathString)
    }

    var isRemote: Bool { package.manifest.packageKind.isRemote }
    var hostsOnlyPackages: Bool { false }
    var isUserManaged: Bool { true }
    var isBranchOrRevisionBased: Bool { false }
    var isPluginExecutionSandboxingDisabled: Bool { false }

    func deviceFamilyIDs() -> Set<Int> {
        xcode.deviceFamilies
    }

    func suggestAlignedPlatformVersionGiveniOSVersion(
        platform: PackageModel.Platform,
        iOSVersion: PlatformVersion
    ) -> String? {
        let name: String
        switch platform {
        case .tvOS: name = "tvOS"
        case .watchOS: name = "watchOS"
        case .visionOS: name = "xrOS"
        default: return nil
        }
        // Use the mapping for the newest iOS version that doesn't exceed the given one.
        guard let versions = xcode.versionMaps["iOS_\(name)"],
              let iOS = versions.keys.filter({ PlatformVersion($0) <= iOSVersion }).max(by: {
                  PlatformVersion($0) < PlatformVersion($1)
              })
        else { return nil }
        return versions[iOS]
    }

    func configureSourceModuleBuildSettings(sourceModule: ResolvedModule, settings: inout ProjectModel.BuildSettings) {
        // Unlike SwiftPM's default delegate, don't configure documentation extraction.
    }

    func customProductType(forExecutable product: PackageModel.Product) -> ProjectModel.Target.ProductType? { nil }
    func shouldPackagesBuildForARM64e(platform: PackageModel.Platform) -> Bool { false }
    func configureProjectBuildSettings(_ buildSettings: inout ProjectModel.BuildSettings) {}
    func customInstallPath(product: PackageModel.Product) -> String? { nil }
    func customProductName(forFramework product: PackageModel.Product) -> String? { nil }
    func customBundleIdentifierPrefix(forFramework product: PackageModel.Product) -> String? { nil }
    func customLibraryType(product: PackageModel.Product) -> PackageModel.ProductType.LibraryType? { nil }
    func customSDKOptions(forPlatform: PackageModel.Platform) -> [String] { [] }
    func addCustomTargets(pifProject: inout ProjectModel.Project) throws -> [PackagePIFBuilder.ModuleOrProduct] { [] }
    func shouldSuppressProductDependency(
        product: PackageModel.Product,
        buildSettings: inout ProjectModel.BuildSettings
    ) -> Bool { false }
    func shouldSetInstallPathForDynamicLib(productName: String) -> Bool { false }
    func configureLibraryProduct(
        product: PackageModel.Product,
        project: inout ProjectModel.Project,
        target: WritableKeyPath<ProjectModel.Project, ProjectModel.Target>,
        additionalFiles: WritableKeyPath<ProjectModel.Group, ProjectModel.Group>
    ) {}
    func validateMacroFingerprint(for macroModule: ResolvedModule) -> Bool { true }
}
