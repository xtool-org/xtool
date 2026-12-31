import Foundation

/// The contents of an `.xcstrings` file.
struct StringCatalog: Decodable, Sendable {
    var sourceLanguage: String
    var strings: [String: Entry]

    struct Entry: Decodable, Sendable {
        var comment: String?
        var extractionState: String?
        var shouldTranslate: Bool?
        var localizations: [String: Localization]?

        /// Whether the string was added to the catalog by hand (or migrated from a
        /// legacy `.strings` file), as opposed to being extracted from source code.
        var isManuallyManaged: Bool {
            extractionState == "manual" || extractionState == "migrated"
        }
    }

    /// A localization of a string, or one case of a variation. Substitutions are only
    /// meaningful on a top-level localization, where they apply to every nested case.
    struct Localization: Decodable, Sendable {
        var stringUnit: StringUnit?
        var stringSet: StringSet?
        var variations: Variations?
        var substitutions: [String: Substitution]?

        init(stringUnit: StringUnit? = nil, variations: Variations? = nil, substitutions: [String: Substitution]? = nil) {
            self.stringUnit = stringUnit
            self.variations = variations
            self.substitutions = substitutions
        }

        private enum CodingKeys: String, CodingKey {
            case stringUnit, stringSet, variations, substitutions
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            stringUnit = try container.decodeIfPresent(StringUnit.self, forKey: .stringUnit)
            stringSet = try container.decodeIfPresent(StringSet.self, forKey: .stringSet)
            variations = try container.decodeIfPresent(Variations.self, forKey: .variations)
            substitutions = try container.decodeIfPresent([String: Substitution].self, forKey: .substitutions)
            // Like xcstringstool, require a value.
            if stringUnit == nil && stringSet == nil && variations == nil {
                throw DecodingError.keyNotFound(
                    CodingKeys.stringUnit,
                    .init(codingPath: container.codingPath, debugDescription: "Missing value")
                )
            }
        }
    }

    struct StringUnit: Decodable, Sendable {
        var state: String?
        var value: String
    }

    struct StringSet: Decodable, Sendable {
        var state: String
        var values: [String]
    }

    struct Variations: Decodable, Sendable {
        var plural: [String: Localization]?
        var device: [String: Localization]?

        private enum CodingKeys: String, CodingKey {
            case plural, device
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            plural = try container.decodeIfPresent([String: Localization].self, forKey: .plural)
            device = try container.decodeIfPresent([String: Localization].self, forKey: .device)
            // Like xcstringstool, reject these up front so that --dry-run fails too.
            for (key, variant) in [plural, device].compactMap(\.self).joined() where variant.stringSet != nil {
                throw StringCatalogDiagnostic("""
                Found a string set nested in a variation, at variationKey '\(key)'. \
                Variations cannot contain string sets.
                """)
            }
        }
    }

    struct Substitution: Decodable, Sendable {
        var argNum: Int?
        var formatSpecifier: String?
        var variations: Variations?
    }

    init(contentsOf url: URL) throws {
        let data = try Data(contentsOf: url)
        do {
            self = try JSONDecoder().decode(StringCatalog.self, from: data)
        } catch let error as DecodingError {
            throw StringCatalogDiagnostic(error)
        }
    }
}

/// An error in a string catalog, reported in the format that SwiftBuild's
/// `StringCatalogCompilerOutputParser` expects.
struct StringCatalogDiagnostic: Error, Sendable {
    var message: String
    /// The language and string key that the error relates to, if any.
    var object: (language: String, key: String)?

    init(_ message: String, language: String, key: String) {
        self.message = message
        self.object = (language, key)
    }

    init(_ message: String) {
        self.message = message
    }

    init(_ error: DecodingError) {
        func describe(_ path: [any CodingKey]) -> String {
            path.map { "'\($0.intValue.map(String.init) ?? $0.stringValue)'" }.joined(separator: " -> ")
        }
        switch error {
        case .keyNotFound(let key, let context):
            let location = context.codingPath.isEmpty ? "" : " inside \(describe(context.codingPath))"
            message = "Missing required key '\(key.stringValue)'\(location)"
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            let location = context.codingPath.isEmpty ? "" : " at \(describe(context.codingPath))"
            message = "\(context.debugDescription)\(location)"
        @unknown default:
            message = "\(error)"
        }
    }

    func formatted(path: String) -> String {
        var line = "\(path): error: \(message)"
        if let object {
            line += " (\(object.language): \(object.key))"
        }
        return line
    }
}
