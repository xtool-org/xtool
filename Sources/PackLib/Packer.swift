import Foundation
import XUtils
import Subprocess

public struct Packer: Sendable {
    public let buildSettings: BuildSettings
    public let plan: Plan

    public init(buildSettings: BuildSettings, plan: Plan) {
        self.plan = plan
        self.buildSettings = buildSettings
    }

    private func build() async throws {
        let xtoolDir = URL(fileURLWithPath: "xtool")
        let packageDir = xtoolDir.appendingPathComponent(".xtool-tmp")
        try? FileManager.default.removeItem(at: packageDir)
        try FileManager.default.createDirectory(at: packageDir, withIntermediateDirectories: true)

        if URL(fileURLWithPath: "Packages").dirExists {
            try FileManager.default.createSymbolicLink(
                atPath: packageDir.appendingPathComponent("Packages").path,
                withDestinationPath: "../../Packages"
            )
        }

        let platformDeclaration = buildSettings.triple.contains("watchos")
            ? ".watchOS(\"\(plan.app.deploymentTarget)\")"
            : ".iOS(\"\(plan.app.deploymentTarget)\")"

        let packageSwift = packageDir.appendingPathComponent("Package.swift")
        let contents = """
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(
            name: "\(plan.app.product)-Builder",
            platforms: [
                \(platformDeclaration),
            ],
            dependencies: [
                .package(name: "RootPackage", path: "../.."),
            ],
            targets: [
                \(
                    plan.iosProducts.map {
                        """
                        .executableTarget(
                            name: "\($0.targetName)",
                            dependencies: [
                                .product(name: "\($0.product)", package: "RootPackage"),
                            ],
                            linkerSettings: \($0.linkerSettings)
                        )
                        """
                    }
                    .joined(separator: ",\n")
                )
            ]
        )\n
        """
        try Data(contents.utf8).write(to: packageSwift)

        for product in plan.iosProducts {
            let sources: URL = packageDir.appendingPathComponent("Sources/\(product.targetName)", isDirectory: true)
            try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
            try Data().write(to: sources.appendingPathComponent("stub.c", isDirectory: false))
        }

        let buildConfig = try await buildSettings
            .withPackagePath(packageDir.path)
            .swiftPMInvocation(
                forTool: "build",
                arguments: [
                    "--scratch-path", ".build",
                    // resolving can cause SwiftPM to overwrite the root package deps
                    // with just the deps needed for the builder package (which is to
                    // say, any "dev dependencies" of the root package may be removed.)
                    // fortunately we've already resolved the root package by this point
                    // in order to dump the plan, so we can skip resolution here to skirt
                    // the issue.
                    "--disable-automatic-resolution",
                ],
            )
        try await Subprocess.run(
            buildConfig,
            output: .currentStandardOutput,
            error: .currentStandardError,
        )
        .checkSuccess()
    }

    private struct WatchBuild: Sendable {
        let triple: String
        let binDir: URL
    }

    private func buildWatchProducts(
        _ watchApp: Plan.Product,
        extensions watchExtensions: [Plan.Product]
    ) async throws -> [WatchBuild] {
        let watchTriples = Self.watchTriples(for: watchApp.architectures, hostTriple: buildSettings.triple)
        guard !watchTriples.isEmpty else {
            throw StringError("No watchOS target triples could be determined for '\(watchApp.product)'.")
        }

        let watchProducts = [watchApp] + watchExtensions
        let xtoolDir = URL(fileURLWithPath: "xtool")
        let watchPackageDir = xtoolDir.appendingPathComponent(".xtool-watch-tmp")
        try? FileManager.default.removeItem(at: watchPackageDir)
        try FileManager.default.createDirectory(at: watchPackageDir, withIntermediateDirectories: true)

        if URL(fileURLWithPath: "Packages").dirExists {
            try FileManager.default.createSymbolicLink(
                atPath: watchPackageDir.appendingPathComponent("Packages").path,
                withDestinationPath: "../../Packages"
            )
        }

        let packageSwift = watchPackageDir.appendingPathComponent("Package.swift")
        let contents = """
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(
            name: "\(watchApp.product)-WatchBuilder",
            platforms: [
                .watchOS("\(watchApp.deploymentTarget)"),
            ],
            dependencies: [
                .package(name: "RootPackage", path: "../.."),
            ],
            targets: [
                \(
                    watchProducts.map {
                        """
                        .executableTarget(
                            name: "\($0.targetName)",
                            dependencies: [
                                .product(name: "\($0.product)", package: "RootPackage"),
                            ],
                            linkerSettings: \($0.linkerSettings)
                        )
                        """
                    }
                    .joined(separator: ",\n")
                )
            ]
        )\n
        """
        try Data(contents.utf8).write(to: packageSwift)

        for product in watchProducts {
            let sources = watchPackageDir.appendingPathComponent("Sources/\(product.targetName)", isDirectory: true)
            try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
            try Data().write(to: sources.appendingPathComponent("stub.c", isDirectory: false))
        }

        var builds: [WatchBuild] = []
        for watchTriple in watchTriples {
            let scratchPath = ".build/watch-\(watchTriple)"
            let buildConfig = try await buildSettings
                .withTriple(watchTriple)
                .withPackagePath(watchPackageDir.path)
                .swiftPMInvocation(
                    forTool: "build",
                    arguments: [
                        "--scratch-path", scratchPath,
                        "--disable-automatic-resolution",
                    ],
                )
            try await Subprocess.run(
                buildConfig,
                output: .currentStandardOutput,
                error: .currentStandardError,
            )
            .checkSuccess()

            let binDir = URL(
                fileURLWithPath: "\(scratchPath)/\(binPath(for: watchTriple))",
                isDirectory: true
            )
            builds.append(WatchBuild(triple: watchTriple, binDir: binDir))
        }

        return builds
    }

    private func binPath(for triple: String) -> String {
        switch buildSettings.buildSystem {
        case .swiftPM:
            "\(triple)/\(buildSettings.configuration.rawValue)"
        case .swiftBuild:
            "out/Products/\(buildSettings.configuration.swiftBuildValue)-\(Self.swiftBuildPlatformName(for: triple))"
        }
    }

    public func pack() async throws -> URL {
        try await build()

        let watchBuilds: [WatchBuild] = if let watchApp = plan.watchApp {
            try await buildWatchProducts(watchApp, extensions: plan.watchExtensions)
        } else {
            []
        }

        let output = try TemporaryDirectory(name: "\(plan.app.product).app")

        let outputURL = output.url

        let binDir = URL(
            fileURLWithPath: ".build/\(binPath(for: buildSettings.triple))",
            isDirectory: true
        )

        try await withThrowingTaskGroup(of: Void.self) { group in
            for product in plan.iosProducts {
                try pack(
                    product: product,
                    binDirs: [binDir],
                    executables: nil,
                    triple: buildSettings.triple,
                    outputURL: product.directory(inApp: outputURL),
                    &group
                )
            }

            if let primaryWatch = watchBuilds.first {
                let watchBinDirs = watchBuilds.map(\.binDir)
                for product in plan.watchProducts {
                    let executables = watchBinDirs.map { $0.appendingPathComponent(product.targetName) }
                    try pack(
                        product: product,
                        binDirs: watchBinDirs,
                        executables: executables,
                        triple: primaryWatch.triple,
                        outputURL: product.directory(inApp: outputURL),
                        &group
                    )
                }
            }

            while !group.isEmpty {
                do {
                    try await group.next()
                } catch is CancellationError {
                    // continue
                } catch {
                    group.cancelAll()
                    throw error
                }
            }
        }

        let dest = URL(fileURLWithPath: "xtool").appendingPathComponent(outputURL.lastPathComponent)
        try? FileManager.default.removeItem(at: dest)
        try output.persist(at: dest)
        return dest
    }

    @Sendable private func pack(
        product: Plan.Product,
        binDirs: [URL],
        executables: [URL]?,
        triple: String,
        outputURL: URL,
        _ group: inout ThrowingTaskGroup<Void, Error>
    ) throws {
        guard let primaryBinDir = binDirs.first else {
            throw StringError("No build output directory available for '\(product.product)'.")
        }

        @Sendable func packFileToRoot(srcName: String) async throws {
            let srcURL = URL(fileURLWithPath: srcName)
            let destURL = outputURL.appendingPathComponent(srcURL.lastPathComponent)
            try FileManager.default.copyItem(at: srcURL, to: destURL)

            try Task.checkCancellation()
        }

        @Sendable func packFile(srcName: String, dstName: String? = nil, sign: Bool = false) async throws {
            let srcURL = URL(fileURLWithPath: srcName, relativeTo: primaryBinDir)
            let dstURL = URL(fileURLWithPath: dstName ?? srcURL.lastPathComponent, relativeTo: outputURL)
            try? FileManager.default.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: srcURL, to: dstURL)

            try Task.checkCancellation()
        }

        // Ensure output directory is available
        try? FileManager.default.createDirectory(at: outputURL, withIntermediateDirectories: true)

        for command in product.resources {
            group.addTask {
                switch command {
                case .bundle(let package, let target):
                    try await packFile(srcName: "\(package)_\(target).bundle")
                case .binaryTarget(let name):
                    try await Self.packBinaryTarget(name: name, binDirs: binDirs, outputURL: outputURL)
                case .library(let name):
                    try await Self.packDynamicLibrary(name: name, binDirs: binDirs, outputURL: outputURL)
                case .root(let source):
                    try await packFileToRoot(srcName: source)
                }
            }
        }
        if let iconPath = product.iconPath {
            group.addTask {
                try await packFileToRoot(srcName: iconPath)
            }
        }
        group.addTask {
            if let executables, executables.count > 1 {
                try await Self.combineExecutables(executables, to: outputURL.appendingPathComponent(product.product))
            } else {
                try await packFile(srcName: product.targetName, dstName: product.product)
            }
        }
        group.addTask {
            let info = Self.buildInfoPlist(for: product, triple: triple)
            let infoPath = outputURL.appendingPathComponent("Info.plist")
            let encodedPlist = try PropertyListSerialization.data(
                fromPropertyList: info,
                format: .xml,
                options: 0
            )
            try encodedPlist.write(to: infoPath)
        }
    }

    private static func isDynamicBinary(at url: URL) -> Bool {
        let magic = Data("!<arch>\n".utf8)
        let thinMagic = Data("!<thin>\n".utf8)
        guard let bytes = try? FileHandle(forReadingFrom: url).read(upToCount: magic.count) else {
            // If we can't find the binary, it might be a static framework that SwiftPM
            // did not copy into the .build directory; no need to embed it.
            return false
        }
        // If the magic matches an archive header, it's a static archive; don't embed it.
        // https://github.com/apple/llvm-project/blob/e716ff14c46490d2da6b240806c04e2beef01f40/llvm/include/llvm/Object/Archive.h#L33
        return bytes != magic && bytes != thinMagic
    }

    private static func hasDistinctSlices(_ urls: [URL]) -> Bool {
        guard urls.count > 1, let firstData = try? Data(contentsOf: urls[0]) else {
            return false
        }
        return urls.dropFirst().contains { (try? Data(contentsOf: $0)) != firstData }
    }

    private static func packBinaryTarget(name: String, binDirs: [URL], outputURL: URL) async throws {
        guard let primaryBinDir = binDirs.first else { return }
        let primaryBinary = URL(fileURLWithPath: "\(name).framework/\(name)", relativeTo: primaryBinDir)
        guard isDynamicBinary(at: primaryBinary) else { return }

        let srcFramework = URL(fileURLWithPath: "\(name).framework", relativeTo: primaryBinDir)
        let dstFramework = URL(fileURLWithPath: "Frameworks/\(name).framework", relativeTo: outputURL)
        try? FileManager.default.createDirectory(
            at: dstFramework.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(at: srcFramework, to: dstFramework)

        if binDirs.count > 1 {
            let slices = binDirs
                .map { URL(fileURLWithPath: "\(name).framework/\(name)", relativeTo: $0) }
                .filter(isDynamicBinary)
            if hasDistinctSlices(slices) {
                try await combineExecutables(slices, to: dstFramework.appendingPathComponent(name))
            }
        }
        try Task.checkCancellation()
    }

    private static func packDynamicLibrary(name: String, binDirs: [URL], outputURL: URL) async throws {
        guard let primaryBinDir = binDirs.first else { return }
        let dylibName = "lib\(name).dylib"
        let dstURL = URL(fileURLWithPath: "Frameworks/\(dylibName)", relativeTo: outputURL)
        try? FileManager.default.createDirectory(
            at: dstURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        if binDirs.count > 1 {
            let slices = binDirs
                .map { URL(fileURLWithPath: dylibName, relativeTo: $0) }
                .filter { FileManager.default.fileExists(atPath: $0.path) }
            if hasDistinctSlices(slices) {
                try await combineExecutables(slices, to: dstURL)
                try Task.checkCancellation()
                return
            }
        }

        let srcURL = URL(fileURLWithPath: dylibName, relativeTo: primaryBinDir)
        try FileManager.default.copyItem(at: srcURL, to: dstURL)
        try Task.checkCancellation()
    }

    internal static func buildInfoPlist(for product: Plan.Product, triple: String) -> [String: any Sendable] {
        var info = product.infoPlist

        if product.type == .application {
            if !triple.contains("watchos") {
                info["UIRequiredDeviceCapabilities"] = ["arm64"]
                info["LSRequiresIPhoneOS"] = true
            }
            info["CFBundleSupportedPlatforms"] = Packer.cfBundleSupportedPlatforms(for: triple)
        } else if product.type.isWatchTarget {
            info["CFBundleSupportedPlatforms"] = Packer.cfBundleSupportedPlatforms(for: triple)
        }

        if let iconPath = product.iconPath {
            let iconName = URL(fileURLWithPath: iconPath).deletingPathExtension().lastPathComponent
            info["CFBundleIconFile"] = iconName
            if info["CFBundleIcons"] == nil {
                info["CFBundleIcons"] = [
                    "CFBundlePrimaryIcon": [
                        "CFBundleIconFiles": [iconName],
                        "UIPrerenderedIcon": true,
                    ] as [String: any Sendable],
                ] as [String: any Sendable]
            }
        }

        return info
    }

    private static func locateLipo() async throws -> URL {
        if let llvmLipo = try? await ToolRegistry.locate("llvm-lipo") {
            return llvmLipo
        }
        if let lipo = try? await ToolRegistry.locate("lipo") {
            return lipo
        }
        #if !os(macOS)
        if let sdk = try? DarwinSDK.current() {
            for name in ["llvm-lipo", "lipo"] {
                let candidate = sdk.bundle.appendingPathComponent("toolset/bin/\(name)")
                if FileManager.default.isExecutableFile(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        #endif
        throw StringError("Could not find 'llvm-lipo' or 'lipo' in PATH to create a universal watchOS binary.")
    }

    private static func combineExecutables(_ executables: [URL], to destination: URL) async throws {
        let lipoURL = try await locateLipo()
        try await Subprocess.run(
            .path(FilePath(lipoURL.path)),
            arguments: .init(["-create"] + executables.map(\.path) + ["-output", destination.path]),
            output: .currentStandardOutput,
            error: .currentStandardError,
        )
        .checkSuccess()
    }

    static func watchTriples(for architectures: [String]?, hostTriple: String) -> [String] {
        let archs = architectures ?? ["arm64", "arm64_32"]
        let triples: [String]
        if hostTriple.contains("simulator") {
            let filtered = archs.compactMap { arch -> String? in
                switch arch {
                case "arm64": "arm64-apple-watchos-simulator"
                case "x86_64": "x86_64-apple-watchos-simulator"
                default: nil
                }
            }
            triples = filtered.isEmpty ? ["arm64-apple-watchos-simulator"] : filtered
        } else {
            let filtered = archs.compactMap { arch -> String? in
                switch arch {
                case "arm64": "arm64-apple-watchos"
                case "arm64_32": "arm64_32-apple-watchos"
                default: nil
                }
            }
            triples = filtered.isEmpty ? ["arm64-apple-watchos", "arm64_32-apple-watchos"] : filtered
        }
        var seen: Set<String> = []
        return triples.filter { seen.insert($0).inserted }
    }

    static func swiftBuildPlatformName(for triple: String) -> String {
        let components = triple.split(separator: "-").map(String.init)
        guard let appleIndex = components.firstIndex(of: "apple"),
              components.indices.contains(appleIndex + 1) else {
            return triple.contains("simulator") ? "iphonesimulator" : "iphoneos"
        }

        let os = components[appleIndex + 1].prefix { !$0.isNumber }
        switch os {
        case "ios" where components.contains("simulator"):
            return "iphonesimulator"
        case "ios":
            return "iphoneos"
        case "watchos" where components.contains("simulator"):
            return "watchsimulator"
        case "watchos":
            return "watchos"
        case "macos", "macosx":
            return "macosx"
        default:
            return components.contains("simulator") ? "iphonesimulator" : "iphoneos"
        }
    }

    static func cfBundleSupportedPlatforms(for triple: String) -> [String] {
        let components = triple.split(separator: "-").map(String.init)
        guard let appleIndex = components.firstIndex(of: "apple"),
              components.indices.contains(appleIndex + 1) else {
            return ["iPhoneOS"]
        }

        let os = components[appleIndex + 1].prefix { !$0.isNumber }
        switch os {
        case "ios" where components.contains("simulator"):
            return ["iPhoneSimulator"]
        case "ios":
            return ["iPhoneOS"]
        case "watchos" where components.contains("simulator"):
            return ["WatchSimulator"]
        case "watchos":
            return ["WatchOS"]
        case "macos", "macosx":
            return ["MacOSX"]
        default:
            return ["iPhoneOS"]
        }
    }
}

extension Plan.Product {
    fileprivate var linkerSettings: String {
        switch self.type {
        case .application, .watchApplication: """
        [
            .unsafeFlags([
                "-Xlinker", "-rpath", "-Xlinker", "@executable_path/Frameworks",
            ]),
        ]
        """
        case .appExtension, .watchAppExtension: """
        [
            // Link to Foundation framework which implements the _NSExtensionMain entrypoint
            .linkedFramework("Foundation"),
            .unsafeFlags([
                // Set the entry point to Foundation`_NSExtensionMain
                "-Xlinker", "-e", "-Xlinker", "_NSExtensionMain",
                // Include frameworks that the host app may use
                "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../../Frameworks",
                // ...as well as our own
                "-Xlinker", "-rpath", "-Xlinker", "@executable_path/Frameworks",
            ]),
        ]
        """
        }
    }
}
