import XUtils
import Foundation
import ArgumentParser
import XKit
import DeveloperAPI
import Subprocess
import XCLIUtils

struct DSDevicesCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "devices",
        abstract: "Interact with devices",
        subcommands: [
            DSDevicesListCommand.self,
            DSDevicesAddCommand.self,
            DSDevicesWatchCommand.self,
        ],
        defaultSubcommand: DSDevicesListCommand.self
    )

    static func registerDevice(
        client: DeveloperAPIClient,
        udid: String,
        name: String
    ) async throws {
        let response = try await client.devicesCreateInstance(
            body: .json(.init(data: .init(
                _type: .devices,
                attributes: .init(
                    name: name,
                    platform: .init(.ios),
                    udid: udid
                )
            )))
        )

        if let conflict = try? response.conflict {
            let existingDevices = try await DeveloperAPIPages(\.links.next) {
                try await client.devicesGetCollection().ok.body.json
            }
            .map(\.data)
            .reduce(into: [], +=)

            if let existing = existingDevices.first(where: {
                $0.attributes?.udid?.caseInsensitiveCompare(udid) == .orderedSame
            }) {
                let displayName = existing.attributes?.name ?? name
                d.out.print("Device is already registered: \(displayName) (\(udid))")
                return
            }

            let detail = (try? conflict.body.json.errors)?
                .map { $0.detail.isEmpty ? $0.title : $0.detail }
                .joined(separator: "; ")
            let reason = (detail?.isEmpty == false ? detail : nil) ?? "HTTP 409 Conflict"
            throw Console.Error("Failed to register device '\(name)' (\(udid)): \(reason)")
        }

        let device = try response.created.body.json.data
        let deviceClass = device.attributes?.deviceClass?.rawValue ?? "UNKNOWN"
        let displayName = device.attributes?.name ?? name
        d.out.print("Registered device: \(displayName) (\(udid)) [id: \(device.id), class: \(deviceClass)]")
    }
}

struct DSDevicesListCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List devices"
    )

    func run() async throws {
        let client = DeveloperAPIClient(auth: try AuthToken.saved().authData())

        let devices = try await DeveloperAPIPages(\.links.next) {
            try await client.devicesGetCollection().ok.body.json
        }
        .map(\.data)
        .reduce(into: [], +=)

        for device in devices {
            d.out.print("- id: \(device.id)")
            guard let attributes = device.attributes else {
                continue
            }

            if let name = attributes.name {
                d.out.print("  name: \(name)")
            }

            if let platform = attributes.platform {
                d.out.print("  platform: \(platform.rawValue)")
            }

            if let udid = attributes.udid {
                d.out.print("  udid: \(udid)")
            }

            if let deviceClass = attributes.deviceClass {
                d.out.print("  device class: \(deviceClass.rawValue)")
            }

            if let status = attributes.status {
                d.out.print("  status: \(status.rawValue)")
            }

            if let model = attributes.model {
                d.out.print("  model: \(model)")
            }

            if let addedDate = attributes.addedDate {
                d.out.print("  added date: \(addedDate.formatted(.dateTime))")
            }
        }
    }
}

struct DSDevicesAddCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add",
        abstract: "Register a device (iPhone, iPad, or Apple Watch) with Apple Developer Services"
    )

    @Argument(help: "The device UDID")
    var udid: String

    @Argument(help: "A display name for the device")
    var name: String

    func run() async throws {
        let client = DeveloperAPIClient(auth: try AuthToken.saved().authData())
        try await DSDevicesCommand.registerDevice(client: client, udid: udid, name: name)
    }
}

struct DSDevicesWatchCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "watch",
        abstract: "Discover paired Apple Watches connected via a USB-attached iPhone"
    )

    @Option(name: .shortAndLong, help: "UDID of the USB-attached iPhone to query")
    var udid: String?

    @Flag(name: .long, help: "Register discovered Apple Watch UDIDs with Apple Developer Services")
    var register = false

    struct DiscoveredWatch: Decodable, Equatable, Sendable {
        let udid: String
        let name: String?
        let productType: String?
        let productVersion: String?
        let buildVersion: String?

        var displayOSVersion: String {
            switch (productVersion, buildVersion) {
            case let (version?, build?):
                return "\(version) (\(build))"
            case let (version?, nil):
                return version
            case let (nil, build?):
                return "build \(build)"
            case (nil, nil):
                return "unknown"
            }
        }

        var recommendedArch: String {
            DSDevicesWatchCommand.recommendedArch(forProductType: productType)
        }
    }

    private struct DiscoveryPayload: Decodable {
        let watches: [DiscoveredWatch]?
        let error: String?
        let message: String?
    }

    internal static func recommendedArch(forProductType productType: String?) -> String {
        guard let productType, productType.hasPrefix("Watch") else {
            return "arm64_32"
        }
        let versionPart = productType.dropFirst("Watch".count)
        let majorString = versionPart.prefix { $0.isNumber }
        if let major = Int(majorString), major >= 7 {
            return "arm64"
        }
        return "arm64_32"
    }

    func run() async throws {
        let watches = try await Self.discoverPairedWatches(phoneUDID: udid)
        guard !watches.isEmpty else {
            d.out.print("No paired Apple Watches found on the connected iPhone.")
            return
        }

        for watch in watches {
            d.out.print("- udid: \(watch.udid)")
            d.out.print("  name: \(watch.name ?? "Apple Watch")")
            if let productType = watch.productType {
                d.out.print("  product type: \(productType)")
            }
            d.out.print("  os version: \(watch.displayOSVersion)")
            d.out.print("  recommended arch: \(watch.recommendedArch)")
        }

        if register {
            let client = DeveloperAPIClient(auth: try AuthToken.saved().authData())
            for watch in watches {
                try await DSDevicesCommand.registerDevice(
                    client: client,
                    udid: watch.udid,
                    name: watch.name ?? "Apple Watch"
                )
            }
        }
    }

    private static let discoveryScript = """
    import asyncio, inspect, json, sys

    async def maybe_await(val):
        if inspect.isawaitable(val):
            return await val
        return val

    def unwrap(raw, key):
        if isinstance(raw, dict):
            return raw.get(key)
        return raw

    async def main():
        try:
            from pymobiledevice3.lockdown import create_using_usbmux
            from pymobiledevice3.services.companion import CompanionProxyService
        except ImportError as e:
            print(json.dumps({"error": "missing_pymobiledevice3", "message": str(e)}))
            sys.exit(2)

        phone_udid = sys.argv[1] if len(sys.argv) > 1 and sys.argv[1] else None
        try:
            lockdown = await maybe_await(create_using_usbmux(serial=phone_udid))
        except Exception as e:
            print(json.dumps({"error": "no_iphone", "message": str(e)}))
            sys.exit(3)

        try:
            service = CompanionProxyService(lockdown)
            raw_devices = await maybe_await(service.list()) or []
            watches = []
            for entry in raw_devices:
                udid = entry if isinstance(entry, str) else entry.get("UDID")
                if not udid:
                    continue
                info = {"udid": udid}
                for prop, key in [
                    ("name", "DeviceName"),
                    ("productType", "ProductType"),
                    ("productVersion", "ProductVersion"),
                    ("buildVersion", "BuildVersion"),
                ]:
                    try:
                        val = await maybe_await(service.get_value(udid, key))
                        val = unwrap(val, key)
                        if val is not None:
                            info[prop] = str(val)
                    except Exception:
                        pass
                watches.append(info)
            print(json.dumps({"watches": watches}))
        finally:
            close_fn = getattr(lockdown, "close", None)
            if callable(close_fn):
                try:
                    await maybe_await(close_fn())
                except Exception:
                    pass

    asyncio.run(main())
    """

    private enum DiscoveryOutcome {
        case found([DiscoveredWatch])
        case missingPyMobileDevice3
        case failed(String)
    }

    private static func discoverPairedWatches(phoneUDID: String?) async throws -> [DiscoveredWatch] {
        let candidates = WatchInstaller.pythonCandidates()

        var missingPyMobileDevice3 = false
        var lastError: String?

        for executable in candidates {
            let outcome = try await runDiscovery(using: executable, phoneUDID: phoneUDID)
            switch outcome {
            case .found(let watches):
                return watches
            case .missingPyMobileDevice3:
                missingPyMobileDevice3 = true
            case .failed(let message):
                lastError = message
            }
        }

        if let lastError {
            throw Console.Error(
                "Failed to discover paired Apple Watches: \(lastError). "
                + "Ensure Python 3 and pymobiledevice3 are installed."
            )
        }

        if missingPyMobileDevice3 {
            throw Console.Error(
                "pymobiledevice3 is required to discover paired Apple Watches. "
                + "Install it with `pip install pymobiledevice3` or `uv tool install pymobiledevice3`."
            )
        }

        throw Console.Error(
            "Failed to run python3 with pymobiledevice3: unknown error. "
            + "Ensure Python 3 and pymobiledevice3 are installed."
        )
    }

    private static func runDiscovery(
        using executable: Subprocess.Executable,
        phoneUDID: String?
    ) async throws -> DiscoveryOutcome {
        let stdout: String
        let stderr: String
        let status: TerminationStatus
        do {
            var args = ["-c", discoveryScript]
            if let phoneUDID {
                args.append(phoneUDID)
            }
            let result = try await Subprocess.run(
                executable,
                arguments: .init(args),
                output: .string(limit: .max, encoding: UTF8.self),
                error: .string(limit: .max, encoding: UTF8.self)
            )
            stdout = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            stderr = result.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
            status = result.terminationStatus
        } catch {
            return .failed(error.localizedDescription)
        }

        if let data = stdout.data(using: .utf8),
           let payload = try? JSONDecoder().decode(DiscoveryPayload.self, from: data) {
            if let watches = payload.watches {
                return .found(watches)
            }
            if payload.error == "missing_pymobiledevice3" {
                return .missingPyMobileDevice3
            }
            if payload.error == "no_iphone" {
                let detail = payload.message.map { ": \($0)" } ?? ""
                throw Console.Error(
                    "Could not connect to a USB-attached iPhone\(detail). "
                    + "Make sure your iPhone is connected via USB, unlocked, and trusted (and usbmuxd is running)."
                )
            }
            if let message = payload.message {
                throw Console.Error("Failed to query paired Apple Watches: \(message)")
            }
        }

        return .failed(stderr.isEmpty ? "python exited with \(status)" : stderr)
    }
}
