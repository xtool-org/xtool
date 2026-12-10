import Foundation
import Subprocess
import XCLIUtils
import XUtils

enum WatchInstaller {
    private static let installScript = #"""
    import asyncio
    import inspect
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

    if not inspect.iscoroutinefunction(create_using_usbmux):
        print(
            "[Watch] Direct watch install requires pymobiledevice3 >= 6 (async API). "
            "Upgrade with `uv tool upgrade pymobiledevice3` or pass `--skip-watch`.",
            flush=True,
        )
        sys.exit(43)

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
            self._forwarded_ports.append(port)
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

    def extract_udids(raw_watches):
        udids = []
        for entry in raw_watches or []:
            udid = entry if isinstance(entry, str) else entry.get("UDID") if isinstance(entry, dict) else None
            if udid:
                udids.append(udid)
        return udids

    async def main():
        phone_udid = sys.argv[1]
        watch_apps = [Path(p) for p in sys.argv[2:]]
        phone_ld = await create_using_usbmux(serial=phone_udid)
        companion = CompanionProxyService(phone_ld)
        lockdown_fwd = None
        service = None
        watch_ld = None
        try:
            watch_udids = extract_udids(await companion.list())
            if not watch_udids:
                print("[Watch] No paired Apple Watch detected; skipping direct watch install.", flush=True)
                return

            watch_udid = watch_udids[0]
            if len(watch_udids) > 1:
                print(
                    f"[Watch] Multiple paired Apple Watches found ({len(watch_udids)}); targeting {watch_udid}.",
                    flush=True,
                )
            lockdown_fwd = await companion.start_forwarding_service_port(62078)
            service = await ServiceConnection.create_using_usbmux(phone_ld.udid, lockdown_fwd)
            print(f"[Watch] Connecting to paired Apple Watch ({watch_udid})...", flush=True)
            print("[Watch] If prompted on your Apple Watch, tap \"Trust\" to pair.", flush=True)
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
            elif service is not None:
                await service.close()
            if lockdown_fwd is not None:
                try:
                    await companion.stop_forwarding_service_port(62078)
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
        let candidates = pythonCandidates()

        var missingReason: String?
        for executable in candidates {
            let args = ["-c", installScript, phoneUDID] + watchApps.map(\.path)
            let status: TerminationStatus
            do {
                let result = try await Subprocess.run(
                    executable,
                    arguments: .init(args),
                    output: .currentStandardOutput,
                    error: .currentStandardError
                )
                status = result.terminationStatus
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                missingReason = error.localizedDescription
                continue
            }
            if status.isSuccess {
                return
            }
            if case .exited(42) = status {
                missingReason = "pymobiledevice3 not found"
                continue
            }
            throw Console.Error(
                "Watch app installation failed (\(status)). "
                + "Pass `--skip-watch` to skip direct Apple Watch deployment."
            )
        }

        if let missingReason {
            d.out.print("[Watch] Skipped direct watch install (\(missingReason)).")
            d.out.print("        Install with `uv tool install pymobiledevice3` to enable direct Apple Watch deployment.")
        }
    }

    static func pythonCandidates() -> [Subprocess.Executable] {
        var candidates: [Subprocess.Executable] = []
        if let venvPython = findPyMobileDevice3Python() {
            candidates.append(.path(venvPython))
        }
        candidates.append(.name("python3"))
        return candidates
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
