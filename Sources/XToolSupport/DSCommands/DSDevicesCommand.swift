import XUtils
import Foundation
import ArgumentParser
import XKit
import DeveloperAPI
import SwiftyMobileDevice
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
        abstract: "Discover paired Apple Watches connected via an iPhone"
    )

    @OptionGroup var connectionOptions: ConnectionOptions

    @Flag(name: .long, help: "Register discovered Apple Watch UDIDs with Apple Developer Services")
    var register = false

    func run() async throws {
        let phone = try await connectionOptions.client()
        let watches = try await WatchAppInstaller.runBlockingIO {
            let lockdown = try LockdownClient(
                device: phone.device,
                label: "xtool",
                performHandshake: true
            )
            let companion = CompanionProxyClient(device: phone.device, lockdownClient: lockdown)
            return try companion.discoverPairedWatches()
        }

        guard !watches.isEmpty else {
            d.out.print("No paired Apple Watches found on \(phone.deviceName).")
            return
        }

        for watch in watches {
            d.out.print("- udid: \(watch.udid)")
            d.out.print("  name: \(watch.name ?? "Apple Watch")")
            if let productType = watch.productType {
                d.out.print("  product type: \(productType)")
            }
            d.out.print("  os version: \(watch.displayOSVersion)")
            let archText = watch.recommendedArch ?? "unknown (keep default universal arm64 + arm64_32)"
            d.out.print("  recommended arch: \(archText)")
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
}
