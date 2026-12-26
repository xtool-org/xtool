#if !os(macOS)
import Foundation
import XUtils

/// Sets up the process's environment for building Darwin code on this platform.
///
/// Builds see the process's environment (see `BuildEnvironment`). Swift Build reads it when
/// creating sessions, and SwiftPM copies its `PATH` into build tool plugin commands when
/// generating PIFs. So this must happen before either, and must be stable: otherwise PIFs
/// generated before the first session would differ from ones generated after it.
enum DarwinBuildEnvironment {
    /// Applies the environment for `toolchain` and `xcode`. Idempotent.
    static func apply(toolchain: DarwinToolchain, xcode: XcodeInstallation) {
        let toolsetPath = toolchain.binDirectory.path
        // swb looks here for tools first...
        set("__XCODE_BUILT_PRODUCTS_DIR_PATHS", toolsetPath)
        // ...but also provide PATH as a fallback for nested tool invocations
        let path = d.rawProcessEnvironment["PATH"] ?? ""
        if !path.split(separator: ":").contains(Substring(toolsetPath)) {
            set("PATH", "\(toolsetPath):\(path)")
        }
        set("XCODE_EXTRA_PLATFORM_FOLDERS", xcode.platformsDirectory.path)
        if let executablePath = Bundle.main.executablePath {
            set("XTL_LOOPBACK_PATH", executablePath)
        }
    }

    /// Applies the environment for the installed toolchain and Xcode, if any.
    ///
    /// Unlike creating a build session, this doesn't install anything or fail if they're missing.
    static func applyIfInstalled() {
        guard let toolchain = DarwinToolchain.installed(),
              let xcode = try? XcodeInstallation.selected() else { return }
        apply(toolchain: toolchain, xcode: xcode)
    }

    /// `setenv` isn't thread-safe, so avoid it when nothing would change.
    private static func set(_ name: String, _ value: String) {
        let environment = d.rawProcessEnvironment
        guard environment[name] != value else { return }
        environment[name] = value
    }
}
#endif
