/// An environment variable that xtool reads.
///
/// Every variable that xtool reads from the command's environment is declared here, so that its
/// ``kind`` says how the project server treats it. Read them with `d.configuration[key]`.
@CollectStatics
package struct ConfigurationKey: Hashable, Sendable, CustomStringConvertible {
    /// How a variable behaves in a long-lived project server, which runs many commands, each
    /// invoked with a different environment.
    package enum Kind: Hashable, Sendable {
        /// Builds see this variable.
        ///
        /// The project server keeps it in its own environment, which everything it runs inherits.
        /// It's part of the server's identity, so changing it restarts the server.
        case build

        /// An xtool setting that's read once per process (e.g. into a `static let`).
        ///
        /// The project server reads it from the environment it was started with. It's part of the
        /// server's identity, so changing it restarts the server.
        case persistentConfig

        /// An xtool setting that's read whenever it's used, so each command sees its own value.
        ///
        /// The project server reads it from the environment of the client that ran the command.
        case transientConfig
    }

    package let name: String
    package let kind: Kind

    private init(_ name: String, kind: Kind) {
        self.name = name
        self.kind = kind
    }

    package var description: String { name }

    // Linux only. Read once, by the live `SystemDirectories`.
    package static let cacheHome = Self("XDG_CACHE_HOME", kind: .persistentConfig)
    package static let configHome = Self("XDG_CONFIG_HOME", kind: .transientConfig)
    package static let debugErrors = Self("XTL_DEBUG_ERRORS", kind: .transientConfig)
    package static let debugTemporaryDirectories = Self("XTL_DEBUG_TMP", kind: .persistentConfig)
    package static let developerServicesLog = Self("XTL_DEV_LOG", kind: .transientConfig)
    // Read when creating HTTP clients, which are shared by the whole process.
    package static let disableTLSValidation = Self("XTL_DISABLE_TLS_VALIDATION", kind: .persistentConfig)
    package static let httpProxy = Self("XTL_HTTP_PROXY", kind: .persistentConfig)
    package static let idleTimeout = Self("XTL_IDLE_TIMEOUT", kind: .persistentConfig)
    package static let oamTarball = Self("XTL_OAM_TARBALL", kind: .transientConfig)
    package static let omnisetteURL = Self("XTL_OMNISETTE_URL", kind: .transientConfig)
    package static let signpost = Self("XTL_SIGNPOST", kind: .transientConfig)
    package static let toolsetTarball = Self("XTL_TOOLSET_TARBALL", kind: .transientConfig)
    // Linux only. Builds apply it to the process's environment, so it can't differ between commands.
    package static let xcodeApp = Self("XTL_XCODE_APP", kind: .persistentConfig)
    package static let xtoolTemporaryDirectory = Self("XTL_TMPDIR", kind: .transientConfig)

    // Part of the build environment used by SWB and other dependencies
    #if os(macOS)
    // Selects the Xcode to build with. Not on Linux, where Swift Build would search it for platforms
    // (duplicating ours) and tools (which are Mach-Os).
    package static let developerDirectory = Self("DEVELOPER_DIR", kind: .build)
    #endif
    package static let home = Self("HOME", kind: .build)
    package static let logName = Self("LOGNAME", kind: .build)
    package static let temporaryDirectory = Self("TMPDIR", kind: .build)
    package static let user = Self("USER", kind: .build)
    package static let usbmuxdSocket = Self("USBMUXD_SOCKET_ADDRESS", kind: .build)
}
