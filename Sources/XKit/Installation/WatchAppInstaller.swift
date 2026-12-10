import Foundation
import SwiftyMobileDevice
import XUtils

/// Discovers embedded `Watch/*.app` bundles inside a signed iOS `.app` and installs
/// them directly to a paired Apple Watch via `companion_proxy` and `streaming_zip_conduit`.
public enum WatchAppInstaller {
    public static func discoverWatchApps(in signedAppDir: URL) -> [URL] {
        let watchDir = signedAppDir.appendingPathComponent("Watch", isDirectory: true)
        guard watchDir.dirExists else { return [] }
        return watchDir.implicitContents
            .filter { $0.pathExtension.lowercased() == "app" && $0.dirExists }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    public static func installEmbeddedWatchApps(
        in signedAppDir: URL,
        phoneDevice: Device,
        phoneLockdown: LockdownClient,
        status: @escaping @Sendable (String) -> Void = { _ in },
        progress: @escaping @Sendable (Double?) -> Void = { _ in }
    ) async throws {
        let watchApps = discoverWatchApps(in: signedAppDir)
        guard !watchApps.isEmpty else { return }

        let companion = CompanionProxyClient(device: phoneDevice, lockdownClient: phoneLockdown)
        let watchUDIDs = try companion.listPairedWatchUDIDs()
        guard let watchUDID = watchUDIDs.first else {
            status("No paired Apple Watch detected; skipping direct watch install.")
            return
        }

        if watchUDIDs.count > 1 {
            status("Multiple paired Apple Watches found (\(watchUDIDs.count)); targeting \(watchUDID).")
        }
        status("Connecting to paired Apple Watch (\(watchUDID))...")
        progress(nil)

        let watchLockdown = try await WatchLockdownClient.connect(
            phoneDevice: phoneDevice,
            companion: companion,
            watchUDID: watchUDID,
            status: status
        )
        defer { watchLockdown.close() }

        let name = watchLockdown.displayName ?? "Apple Watch"
        let product = watchLockdown.productType.map { " (\($0))" } ?? ""
        status("Connected to \(name)\(product)")

        for watchApp in watchApps {
            try Task.checkCancellation()
            status("Installing \(watchApp.lastPathComponent) to Apple Watch...")
            let serviceChannel = try watchLockdown.startService(StreamingZipConduitClient.serviceIdentifier)
            let conduit = StreamingZipConduitClient(channel: serviceChannel)
            try conduit.install(
                appAt: watchApp,
                developer: true,
                progress: { stage, value in
                    status("Watch: \(stage)")
                    progress(value)
                }
            )
            progress(1)
        }
    }
}
