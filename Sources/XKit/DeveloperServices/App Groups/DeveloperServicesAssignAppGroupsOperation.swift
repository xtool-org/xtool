//
//  DeveloperServicesAssignAppGroupsOperation.swift
//  XKit
//
//  Created by Kabir Oberai on 14/10/19.
//  Copyright © 2019 Kabir Oberai. All rights reserved.
//

import Foundation
import DeveloperAPI
import XUtils

public struct DeveloperServicesAssignAppGroupsOperation: DeveloperServicesOperation {

    public let context: SigningContext
    public let groupIDs: [DeveloperServicesAppGroup.GroupID]
    public let appID: Components.Schemas.BundleId
    public let xcodeAuthData: XcodeAuthData

    private let client: DeveloperServicesClient

    public init?(
        context: SigningContext,
        groupIDs: [DeveloperServicesAppGroup.GroupID],
        appID: Components.Schemas.BundleId
    ) {
        self.context = context
        self.groupIDs = groupIDs
        self.appID = appID

        guard case .xcode(let authData) = context.auth else { return nil }
        self.xcodeAuthData = authData

        self.client = DeveloperServicesClient(authData: authData)
    }

    /// The team's existing app groups, keyed by sanitized ID.
    private func fetchAppGroups() async throws -> [String: DeveloperServicesAppGroup] {
        let groups = try await client.send(DeveloperServicesListAppGroupsRequest(
            platform: .iOS, teamID: xcodeAuthData.teamID
        ))
        let sanitized = groups.map { (ProvisioningIdentifiers.sanitize(groupID: $0.groupID), $0) }
        return Dictionary(sanitized, uniquingKeysWith: { $1 })
    }

    private func getOrCreateAppGroup(
        _ groupID: DeveloperServicesAppGroup.GroupID,
        existingGroups: [String: DeveloperServicesAppGroup]
    ) async throws -> DeveloperServicesAppGroup {
        let sanitized = ProvisioningIdentifiers.sanitize(groupID: groupID)
        if let existingGroup = existingGroups[sanitized] {
            return existingGroup
        }
        let groupID = ProvisioningIdentifiers.groupID(fromSanitized: sanitized, context: context)
        let name = ProvisioningIdentifiers.groupName(fromSanitized: sanitized)
        let request = DeveloperServicesAddAppGroupRequest(
            platform: .iOS,
            teamID: xcodeAuthData.teamID,
            name: name,
            groupID: groupID
        )
        do {
            return try await client.send(request)
        } catch let error as DeveloperServicesAPIVersionLegacy.Error {
            // An app and its extensions are registered concurrently and usually share a group, so
            // another operation may have created this one after we fetched `existingGroups`.
            guard let group = try? await fetchAppGroups()[sanitized] else { throw error }
            return group
        }
    }

    public func perform() async throws -> [DeveloperServicesAppGroup.GroupID] {
        let existing = try await fetchAppGroups()
        let groups = try await groupIDs.concurrentMap { groupID in
            try await getOrCreateAppGroup(groupID, existingGroups: existing)
        }

        _ = try await client.send(
            DeveloperServicesAssignAppGroupRequest(
                platform: .iOS,
                teamID: xcodeAuthData.teamID,
                appIDID: appID.id,
                groupIDs: groups.map(\.id)
            )
        )

        return groups.map(\.groupID)
    }

}
