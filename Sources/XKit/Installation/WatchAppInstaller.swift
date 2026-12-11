import ConcurrencyExtras
import Foundation
import SwiftyMobileDevice
import XUtils

/// Discovers embedded `Watch/*.app` bundles inside a signed iOS `.app` and installs
/// them directly to a paired Apple Watch via `companion_proxy` and `streaming_zip_conduit`.
public enum WatchAppInstaller {
    private static let ioQueue = DispatchQueue(label: "sh.xtool.watch-io", qos: .userInitiated)

    /// Offloads blocking libimobiledevice / TLS socket I/O off Swift's cooperative thread pool.
    public static func runBlockingIO<T: Sendable>(
        _ body: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                do {
                    continuation.resume(returning: try body())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    internal static func runBlockingIOIgnoringError(
        _ body: @escaping @Sendable () -> Void
    ) async {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                body()
                continuation.resume()
            }
        }
    }

    public static func discoverWatchApps(in signedAppDir: URL) -> [URL] {
        let watchDir = signedAppDir.appendingPathComponent("Watch", isDirectory: true)
        guard watchDir.dirExists else { return [] }
        return watchDir.implicitContents
            .filter { $0.pathExtension.lowercased() == "app" && $0.dirExists }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    public enum Outcome: Equatable, Sendable {
        case noWatchApps
        case noPairedWatch
        case installed(Int)
    }

    @discardableResult
    public static func installEmbeddedWatchApps(
        in signedAppDir: URL,
        phoneDevice: Device,
        phoneLockdown: LockdownClient,
        status: @escaping @Sendable (String) -> Void = { _ in },
        progress: @escaping @Sendable (Double?) -> Void = { _ in }
    ) async throws -> Outcome {
        let watchApps = discoverWatchApps(in: signedAppDir)
        guard !watchApps.isEmpty else { return .noWatchApps }

        let companion = CompanionProxyClient(device: phoneDevice, lockdownClient: phoneLockdown)
        let watchUDIDs = try await runBlockingIO { try companion.listPairedWatchUDIDs() }
        guard let watchUDID = watchUDIDs.first else {
            return .noPairedWatch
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

        let installError: (any Swift.Error)?
        do {
            let name = watchLockdown.displayName ?? "Apple Watch"
            let product = watchLockdown.productType.map { " (\($0))" } ?? ""
            status("Connected to \(name)\(product)")

            let cancelled = LockIsolated(false)
            let activeChannel = LockIsolated<WatchChannel?>(nil)
            try await withTaskCancellationHandler {
                for watchApp in watchApps {
                    try await installSingleWatchApp(
                        watchApp,
                        using: watchLockdown,
                        cancelled: cancelled,
                        activeChannel: activeChannel,
                        status: status,
                        progress: progress
                    )
                    progress(1)
                }
            } onCancel: {
                cancelled.setValue(true)
                watchLockdown.cancel()
                activeChannel.value?.cancel()
            }
            installError = nil
        } catch {
            installError = error
        }

        await runBlockingIOIgnoringError { watchLockdown.close() }
        if let installError {
            throw installError
        }
        try Task.checkCancellation()
        return .installed(watchApps.count)
    }

    private static let coordinatorRetryDelaysSeconds = [3, 5]

    private static func installSingleWatchApp(
        _ watchApp: URL,
        using watchLockdown: WatchLockdownClient,
        cancelled: LockIsolated<Bool>,
        activeChannel: LockIsolated<WatchChannel?>,
        status: @escaping @Sendable (String) -> Void,
        progress: @escaping @Sendable (Double?) -> Void
    ) async throws {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            status("Installing \(watchApp.lastPathComponent) to Apple Watch...")
            do {
                try await runBlockingIO {
                    let serviceChannel = try watchLockdown.startService(
                        StreamingZipConduitClient.serviceIdentifier
                    )
                    activeChannel.setValue(serviceChannel)
                    defer { activeChannel.setValue(nil) }
                    if cancelled.value {
                        serviceChannel.cancel()
                        throw CancellationError()
                    }
                    let conduit = StreamingZipConduitClient(channel: serviceChannel)
                    try conduit.install(
                        appAt: watchApp,
                        developer: true,
                        isCancelled: { cancelled.value },
                        progress: { stage, value in
                            status("Watch: \(stage)")
                            progress(value)
                        }
                    )
                }
                return
            } catch let conduitError as StreamingZipConduitClient.Error
                where conduitError.isCoordinatorConflict
                    && attempt < coordinatorRetryDelaysSeconds.count {
                let delay = coordinatorRetryDelaysSeconds[attempt]
                attempt += 1
                status("Watch install busy (companion sync); retrying in \(delay)s...")
                progress(nil)
                try await Task.sleep(for: .seconds(delay))
            }
        }
    }
}
