//
//  ProvisioningIdentifiers.swift
//  XKit
//
//  Created by Kabir Oberai on 14/10/19.
//  Copyright © 2019 Kabir Oberai. All rights reserved.
//

import Foundation

enum ProvisioningIdentifiers {}

extension ProvisioningIdentifiers {

    static let idPrefix = "XTL-"
    static let groupPrefix = "group."
    static let namePrefix = "XTool "

    static func sanitize(identifier: String) -> String {
        guard identifier.hasPrefix(Self.idPrefix) else { return identifier }
        return identifier.split(separator: ".").dropFirst().joined(separator: ".")
    }

    static func identifier(fromSanitized sanitized: String, context: SigningContext) -> String {
        identifier(fromSanitized: sanitized, identityID: context.auth.identityID)
    }

    static func identifier(fromSanitized sanitized: String, identityID: String) -> String {
        let uuid = identityID.split(separator: "-")[0].uppercased()
        return "\(Self.idPrefix)\(uuid).\(sanitized)"
    }

    /// The keychain access group to sign with for a group that an app's
    /// entitlements declare, such as `$(AppIdentifierPrefix)com.example.shared`
    /// or `ABCDE12345.com.example.shared`.
    ///
    /// The group gets the signing team's prefix and the same `XTL-<id>.`
    /// prefix as the bundle IDs, so an app and its extensions that declare the
    /// same group share it, just as they do when Xcode signs them. A wildcard
    /// group keeps its name.
    static func keychainGroup(fromDeclared declared: String, teamID: String, identityID: String) -> String {
        var group = Substring(declared)
        for variable in ["$(AppIdentifierPrefix)", "$(TeamIdentifierPrefix)"] where group.hasPrefix(variable) {
            group = group.dropFirst(variable.count)
        }
        if let dot = group.firstIndex(of: "."),
            group.distance(from: group.startIndex, to: dot) == 10,
            group[..<dot].allSatisfy({ ($0.isUppercase || $0.isNumber) && $0.isASCII }) {
            group = group[group.index(after: dot)...]
        }
        if group.contains("*") {
            return "\(teamID).\(group)"
        }
        let sanitized = sanitize(identifier: String(group))
        return "\(teamID).\(identifier(fromSanitized: sanitized, identityID: identityID))"
    }

    static func safeify(identifier: String) -> String {
        identifier.replacingOccurrences(of: ".", with: " ")
    }

    static func sanitize(groupID: DeveloperServicesAppGroup.GroupID) -> String {
        var id = groupID.rawValue
        if id.hasPrefix(Self.groupPrefix) { id.removeFirst(Self.groupPrefix.count) }
        return sanitize(identifier: id)
    }

    static func groupID(fromSanitized sanitized: String, context: SigningContext) -> DeveloperServicesAppGroup.GroupID {
        .init(rawValue: "\(Self.groupPrefix)\(identifier(fromSanitized: sanitized, context: context))")
    }

    static func groupName(fromSanitized sanitized: String) -> String {
        "\(Self.namePrefix)group \(safeify(identifier: sanitized))"
    }

    static func appName(fromSanitized sanitized: String) -> String {
        "\(Self.namePrefix)\(safeify(identifier: sanitized))"
    }

}
