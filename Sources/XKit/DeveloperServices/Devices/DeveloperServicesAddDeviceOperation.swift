import Foundation
import DeveloperAPI
import XUtils

public struct DeveloperServicesAddDeviceOperation: DeveloperServicesOperation {
    public let context: SigningContext
    public init(context: SigningContext) {
        self.context = context
    }

    public func perform() async throws {
        guard let targetDevice = context.targetDevice else { return }

        // try to register the device
        let response = try await context.developerAPIClient.devicesCreateInstance(
            body: .json(.init(data: .init(
                _type: .devices,
                attributes: .init(
                    name: targetDevice.name,
                    platform: .init(.ios),
                    udid: targetDevice.udid
                )
            )))
        )

        // we get a 409 CONFLICT if the device was already registered.
        // handle this by returning gracefully.
        if let conflict = try? response.conflict {
            // Already registered is the usual case (ENTITY_ERROR, "A device with number '…' already exists on this
            // team."). Report any other conflict (e.g. the team's device limit): provisioning fails later without it.
            if case let .json(body) = conflict.body {
                let other = (body.errors ?? []).filter { !$0.detail.contains("already exists") }
                if !other.isEmpty {
                    let why = other.map { "\($0.code): \($0.detail)" }.joined(separator: "; ")
                    stderrPrint("warning: registering device \(targetDevice.udid) returned 409: \(why)")
                }
            }
            return
        }

        // otherwise, we should get a 201 CREATED to indicate that the device
        // was added. any other case is unexpected, and this will throw.
        _ = try response.created
    }

}
