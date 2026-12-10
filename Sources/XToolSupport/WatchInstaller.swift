import Foundation
import Subprocess
import XCLIUtils
import XUtils

enum WatchInstaller {
    private static let installScript = #"""
    import asyncio
    import sys
    from pathlib import Path

    try:
        from pymobiledevice3.lockdown import DEFAULT_LABEL, SYSTEM_BUID, LockdownClient, create_using_usbmux
        from pymobiledevice3.service_connection import ServiceConnection
        from pymobiledevice3.services.companion import CompanionProxyService
        from pymobiledevice3.services.streaming_zip_conduit import StreamingZipConduitService
    except Exception:
        print("XTOOL_WATCH_STATUS:missing_pymobiledevice3", flush=True)
        sys.exit(42)

    class CompanionLockdownClient(LockdownClient):
        def __init__(self, service, host_id, phone_udid, companion, identifier=None,
                     label=DEFAULT_LABEL, system_buid=SYSTEM_BUID, pair_record=None,
                     pairing_records_cache_folder=None, port=62078):
            super().__init__(service, host_id, identifier, label, system_buid,
                             pair_record, pairing_records_cache_folder, port)
            self.phone_udid = phone_udid
            self.companion = companion
            self._forwarded_ports = []

        async def create_service_connection(self, port, ssl_context=None, strip_ssl=False):
            fwd_port = await self.companion.start_forwarding_service_port(port)
            self._forwarded_ports.append(fwd_port)
            return await ServiceConnection.create_using_usbmux(
                self.phone_udid, fwd_port, ssl_context=ssl_context, strip_ssl=strip_ssl
            )

        async def cleanup_forwards(self):
            for p in self._forwarded_ports:
                try:
                    await self.companion.stop_forwarding_service_port(p)
                except Exception:
                    pass
            self._forwarded_ports.clear()

    async def main():
        phone_udid = sys.argv[1]
        watch_apps = [Path(p) for p in sys.argv[2:]]
        phone_ld = await create_using_usbmux(serial=phone_udid)
        companion = CompanionProxyService(phone_ld)
        watches = await companion.list()
        if not watches:
            print("[Watch] No paired Apple Watch detected; skipping direct watch install.", flush=True)
            return

        watch_udid = watches[0]
        lockdown_fwd = await companion.start_forwarding_service_port(62078)
        service = await ServiceConnection.create_using_usbmux(phone_ld.udid, lockdown_fwd)
        watch_ld = None
        try:
            print(f"[Watch] Connecting to paired Apple Watch ({watch_udid})...", flush=True)
            watch_ld = await CompanionLockdownClient.create(
                service,
                identifier=watch_udid,
                autopair=True,
                pair_timeout=120.0,
                phone_udid=phone_ld.udid,
                companion=companion,
                port=62078,
            )
            print(f"[Watch] Connected: {watch_ld.display_name} ({watch_ld.product_type})", flush=True)
            for app_path in watch_apps:
                print(f"[Watch] Streaming & installing {app_path.name}...", flush=True)
                async with StreamingZipConduitService(watch_ld) as conduit:
                    await conduit.install(app_path, developer=True)
                print(f"[Watch] Installed {app_path.name}!", flush=True)
        finally:
            if watch_ld is not None:
                await watch_ld.cleanup_forwards()
                await watch_ld.close()
            else:
                await service.close()
            try:
                await companion.stop_forwarding_service_port(lockdown_fwd)
            except Exception:
                pass
            try:
                await phone_ld.close()
            except Exception:
                pass

    asyncio.run(main())
    """#

    static func discoverWatchApps(in signedAppDir: URL) -> [URL] {
        let watchDir = signedAppDir.appendingPathComponent("Watch", isDirectory: true)
        guard watchDir.dirExists else { return [] }
        return watchDir.implicitContents
            .filter { $0.pathExtension.lowercased() == "app" && $0.dirExists }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func installEmbeddedWatchApps(in signedAppDir: URL, phoneUDID: String) async throws {
        let watchApps = discoverWatchApps(in: signedAppDir)
        guard !watchApps.isEmpty else { return }

        d.out.print("")
        var candidates: [Subprocess.Executable] = []
        if let venvPython = findPyMobileDevice3Python() {
            candidates.append(.path(venvPython))
        }
        candidates.append(.name("python3"))

        var lastExit: TerminationStatus?
        for executable in candidates {
            let args = ["-c", installScript, phoneUDID] + watchApps.map(\.path)
            let result = try await Subprocess.run(
                executable,
                arguments: .init(args),
                output: .currentStandardOutput,
                error: .currentStandardError
            )
            if result.terminationStatus.isSuccess {
                return
            }
            if case .exited(42) = result.terminationStatus {
                lastExit = result.terminationStatus
                continue
            }
            throw Console.Error("Watch app installation failed (\(result.terminationStatus)).")
        }

        if let lastExit {
            d.out.print("[Watch] Skipped direct watch install: pymobiledevice3 not found (\(lastExit)).")
            d.out.print("        Install with `uv tool install pymobiledevice3` to enable direct Apple Watch deployment.")
        }
    }

    private static func findPyMobileDevice3Python() -> FilePath? {
        var searchDirs = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
        let localBin = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/bin").path
        if !searchDirs.contains(localBin) {
            searchDirs.append(localBin)
        }

        for dir in searchDirs {
            let cliPath = URL(fileURLWithPath: dir).appendingPathComponent("pymobiledevice3").path
            guard FileManager.default.isExecutableFile(atPath: cliPath),
                  let content = try? String(contentsOfFile: cliPath, encoding: .utf8),
                  let firstLine = content.split(separator: "\n", maxSplits: 1).first,
                  firstLine.hasPrefix("#!") else {
                continue
            }
            let shebang = firstLine.dropFirst(2).trimmingCharacters(in: .whitespaces)
            guard let interpreter = shebang.split(separator: " ").first.map(String.init),
                  interpreter != "/usr/bin/env",
                  FileManager.default.isExecutableFile(atPath: interpreter) else {
                continue
            }
            return FilePath(interpreter)
        }
        return nil
    }
}
