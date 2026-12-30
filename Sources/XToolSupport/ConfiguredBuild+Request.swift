import Dependencies
import Foundation
import SwiftBuild
import XUtils

extension ConfiguredBuild {
    /// The request for `scope`'s configuration and triple, with no targets configured.
    ///
    /// Throws if `scope.triple` is invalid.
    nonisolated func baseRequest(for scope: BuildScope) async throws -> SWBBuildRequest {
        Self.makeRequest(
            parameters: parameters,
            scope: scope,
            projectDirectory: projectDirectory,
            targetInfo: try await targetInfo(triple: scope.triple),
            runtimeResourcePath: runtimeResourcePath,
            cachesCompilations: try await d.toolchain.swiftVersion.supportsCompilationCaching,
            session: swiftBuildSession
        )
    }

    /// The request that builds `targets` with `scope`'s configuration and triple.
    nonisolated func request(
        for scope: BuildScope,
        targets: BuildScope.ResolvedTargets
    ) async throws -> SWBBuildRequest {
        var request = try await baseRequest(for: scope)
        request.useImplicitDependencies = targets.buildImplicitDependencies
        request.configuredTargets = targets.buildTargets.map { SWBConfiguredTarget(guid: $0.value) }
        return request
    }

    /// The request for a build with `parameters` and `scope`'s configuration and triple.
    ///
    /// - Parameters:
    ///   - targetInfo: The build service's info for `scope.triple`.
    ///   - runtimeResourcePath: The host toolchain's runtime resource directory.
    ///   - cachesCompilations: Whether to reuse the results of earlier compilations with the same inputs.
    private static func makeRequest(
        parameters configured: Parameters,
        scope: BuildScope,
        projectDirectory: URL,
        targetInfo: SWBBuildTargetInfo,
        runtimeResourcePath: FilePath,
        cachesCompilations: Bool,
        session: SwiftBuildSession
    ) -> SWBBuildRequest {
        let (configuration, triple) = (scope.configuration, scope.triple)
        let (hotReloadable, arena) = (configured.hotReloadable, configured.arena)
        // buildTargetInfo validates the triple's structure. Like SwiftPM's archName,
        // preserve the architecture spelling from its first component.
        let arch = String(triple.prefix { $0 != "-" })
        var parameters = SWBBuildParameters()
        parameters.activeRunDestination = SWBRunDestinationInfo(
            buildTarget: .toolchainSDK(
                platform: targetInfo.platformName,
                sdk: targetInfo.sdkName,
                sdkVariant: targetInfo.sdkVariant,
            ),
            targetArchitecture: arch,
            supportedArchitectures: [arch],
            disableOnlyActiveArch: false,
        )
        parameters.activeArchitecture = arch

        var overrides: [String: String] = [:]
        var targetLinkerFlags = "$(inherited)"
        var targetSwiftFlags = "$(inherited)"

        let layout = ProjectLayout(project: projectDirectory)
        // projects can check this to determine that they're being built with xtool
        overrides["XTL_BUILD"] = "YES"
        // if you have a macOS Xcode project with a package dependency, and build in debug
        // mode, the Xcode targets will use [arm64, x86_64] but the package targets will
        // only declare [arm64], causing the build to fail
        overrides["ONLY_ACTIVE_ARCH"] = "YES"
        // swb ignores ONLY_ACTIVE_ARCH for targets that can't run on the destination. It builds macros and other
        // host tools for this machine regardless, but would build their dependencies (e.g. swift-syntax) for
        // every architecture.
        overrides["ARCHS[__host_platform=YES][__destination_platform=NO]"] = "$(HOST_ARCH)"
        if cachesCompilations {
            overrides.merge(compilationCachingOverrides(layout: layout)) { $1 }
        }
        // force ad-hoc signing during the build process. we'll provision & re-sign
        // with the proper identity later.
        #if os(macOS)
        overrides["CODE_SIGN_IDENTITY"] = "-"
        #else
        // on Linux, host targets (eg macros) should not receive Darwin codesigning flags
        overrides["CODE_SIGN_IDENTITY[__destination_platform=YES]"] = "-"
        #endif
        overrides["AD_HOC_CODE_SIGNING_ALLOWED"] = "YES"
        // when LINKER_DRIVER=swiftc, LC_BUILD_VERSION.sdk is not set correctly by default.
        // specifically, it invokes the clang linker-driver with `--sysroot ...` but Clang
        // only looks at `-isysroot` to determine the SDK version. this primarily affects
        // SwiftPM targets since they use LINKER_DRIVER=auto (instead of `=clang`). fix
        // by explicitly passing `-isysroot` when the driver is swiftc.
        overrides["XTL_LDFLAGS_swiftc"] = #"-Xclang-linker -isysroot -Xclang-linker "$(SDKROOT)""#
        targetLinkerFlags += " $(XTL_LDFLAGS_$(LINKER_DRIVER))"
        if hotReloadable {
            // lets us ask for per-file compile commands via generatePreviewInfo
            overrides["ENABLE_XOJIT_PREVIEWS"] = "YES"
            // mutually exclusive with ENABLE_XOJIT_PREVIEWS
            overrides["ENABLE_PREVIEWS"] = "NO"
            // XOJIT previews would otherwise split the app into a stub executable + debug dylib
            overrides["ENABLE_DEBUG_DYLIB"] = "NO"
            // route calls through stubs so that reloaded symbols can be interposed
            targetLinkerFlags += " -Xlinker -interposable"
            // https://kyleye.top/posts/debugreplaceableview-multiple-type-erasers/
            // https://www.guardsquare.com/blog/behind-swiftui-previews
            overrides["SWIFT_ENABLE_OPAQUE_TYPE_ERASURE"] = "YES"
            targetSwiftFlags += " -Xfrontend -enable-private-imports"
        }
        // Only override deployment targets when the triple explicitly includes a version.
        // Otherwise each package retains the deployment targets from its manifest.
        if let setting = targetInfo.deploymentTargetSettingName, let version = targetInfo.deploymentTarget {
            overrides[setting] = version
        }

        switch configuration {
        case .debug:
            parameters.configurationName = configuration.swiftBuildValue
            parameters.action = "build"
        case .release:
            parameters.configurationName = configuration.swiftBuildValue
            parameters.action = "install"
            overrides["DSTROOT"] = layout.install(triple: triple).path
            overrides["INSTALL_PATH"] = "/"
        }

        #if !os(macOS)
        // we don't have appintentsmetadataprocessor yet
        overrides["LM_SKIP_METADATA_EXTRACTION"] = "1"
        // CopyStringsFile can only detect the encoding of a .strings file on Darwin, so
        // default to UTF-8 unless the project or file reference says otherwise. Files
        // without a reference (like those compiled from string catalogs) need this.
        overrides["STRINGS_FILE_INPUT_ENCODING"] = "$(inherited:default=$(InputFileTextEncoding:default=utf-8))"
        // Our toolset doesn't yet include the tapi tool
        overrides["EAGER_LINKING"] = "NO"
        overrides["GENERATE_TEXT_BASED_STUBS"] = "NO"
        overrides["GENERATE_INTERMEDIATE_TEXT_BASED_STUBS"] = "NO"
        overrides["SUPPORTS_TEXT_BASED_API"] = "NO"
        // equivalent of our SwiftPM-era `toolset.json` config
        let toolchain = session.darwinToolchain
        let bin = toolchain.binDirectory.path
        overrides["PBXCP_BITCODE_STRIP_TOOL[__destination_platform=YES]"] = "\(bin)/bitcode_strip"
        overrides["ALTERNATE_LINKER[__destination_platform=YES]"] = "lld"
        overrides["ALTERNATE_LINKER_PATH[__destination_platform=YES]"] = "\(bin)/ld64.lld"
        overrides["AR[__destination_platform=YES]"] = "\(bin)/llvm-lib"
        overrides["LIBTOOL[__destination_platform=YES]"] = "\(bin)/llvm-lib"
        let developerDir = session.xcode.developerDirectory.path
        let swiftResourceDir = "\(developerDir)/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift"
        overrides["SWIFT_RESOURCE_DIR[__destination_platform=YES]"] = swiftResourceDir
        overrides["SWIFT_LIBRARY_PATH[__destination_platform=YES]"] = "\(swiftResourceDir)/$(PLATFORM_NAME)"
        let hostClangResources = runtimeResourcePath.appending("clang")
        // Compile with the host's intrinsic headers...
        overrides["CLANG_RESOURCE_DIR[__destination_platform=YES]"] = hostClangResources.string
        // ...but at link time, point to Apple's Darwin compiler runtimes (incl OS availability helpers)
        // from the Xcode toolchain.
        overrides["CLANG_RESOURCE_DIR_CLANG[__destination_platform=YES]"] = "\(swiftResourceDir)/clang"
        overrides["CLANG_RESOURCE_DIR_SWIFTC[__destination_platform=YES]"] = "\(swiftResourceDir)/clang"
        // Use OpenAppleMacrosServer, which reimplements Apple's proprietary macros.
        // Also explicitly enable cross-import-overlays: they're on by default in Apple Swift
        // but off by default in OSS Swift.
        targetSwiftFlags += " " + """
        -external-plugin-path "\(toolchain.pluginsDirectory.path)#\(toolchain.macrosServer.path)" \
        -Xfrontend -enable-cross-import-overlays
        """
        // swb only knows the Xcode version when building with Xcode itself, so tell it
        // explicitly. This populates Info.plist keys like DTXcode and DTXcodeBuild.
        for (key, value) in session.xcode.versionInfo?.buildSettings ?? [:] {
            overrides[key] = value
        }
        #endif

        overrides["OTHER_LDFLAGS[__destination_platform=YES]"] = targetLinkerFlags
        overrides["OTHER_SWIFT_FLAGS[__destination_platform=YES]"] = targetSwiftFlags

        var overridesTable = SWBSettingsTable()
        for (key, value) in overrides {
            overridesTable.set(value: value, for: key)
        }
        parameters.overrides.synthesized = overridesTable

        var request = SWBBuildRequest()
        request.parameters = parameters
        request.setArena(layout)
        switch arena {
        case .build: return request
        case .index: return request.withIndexBuildArena(in: layout.index)
        }
    }

    /// Settings that cache what compilers output, so that we don't have to compile the same inputs again after e.g.
    /// cleaning the project, switching branches, or creating a worktree.
    private static func compilationCachingOverrides(layout: ProjectLayout) -> [String: String] {
        // Paths are part of what identifies a compilation. Replace the ones that depend on where the project is, so
        // that copies of a project can use each other's results.
        let mappings = layout.prefixMap.map { "\"\($0.path)=\($0.prefix)\"" }.joined(separator: " ")
        var overrides = [
            // only the default, so that projects can opt out
            "COMPILATION_CACHE_ENABLE_CACHING_DEFAULT": "YES",
            // swb would otherwise use up to half of the free space on the disk
            "COMPILATION_CACHE_LIMIT_SIZE": "$(inherited:default=10G)",
        ]
        for compiler in ["CLANG", "SWIFT"] {
            overrides["\(compiler)_ENABLE_PREFIX_MAPPING"] = "YES"
            // This uses the same prefixes for different directories in each target, but debuggers need a single map
            // for the whole app. Ours covers the same directories.
            overrides["\(compiler)_ENABLE_PROJECT_PREFIX_MAPPING"] = "NO"
            overrides["\(compiler)_OTHER_PREFIX_MAPPINGS"] = "$(inherited) \(mappings)"
        }
        #if !os(macOS)
        // requires explicit modules, which swb doesn't use when building for Linux
        overrides["SWIFT_ENABLE_COMPILE_CACHE[__destination_platform=NO]"] = "NO"
        // only supported for Mach-O
        overrides["CLANG_CACHE_FINE_GRAINED_OUTPUTS[__destination_platform=NO]"] = "NO"
        #endif
        return overrides
    }
}

extension SWBBuildRequest {
    fileprivate mutating func setArena(_ layout: ProjectLayout) {
        let derivedDataPath = layout.derivedData
        let arenaInfo = SWBArenaInfo(
            // As with Xcode, projects share the caches that swb puts here. Everything that's specific to the
            // project goes in one of the other directories.
            derivedDataPath: layout.shared.path,
            buildProductsPath: derivedDataPath.appending(path: "Build/Products").path,
            buildIntermediatesPath: derivedDataPath.appending(path: "Build/Intermediates.noindex").path,
            pchPath: derivedDataPath.path,
            indexRegularBuildProductsPath: nil,
            indexRegularBuildIntermediatesPath: nil,
            indexPCHPath: derivedDataPath.path,
            indexDataStoreFolderPath: layout.indexStore.path,
            indexEnableDataStore: parameters.arenaInfo?.indexEnableDataStore ?? false
        )

        parameters.arenaInfo = arenaInfo
        configuredTargets = configuredTargets.map { configuredTarget in
            var configuredTarget = configuredTarget
            configuredTarget.parameters?.arenaInfo = arenaInfo
            return configuredTarget
        }
    }
}
