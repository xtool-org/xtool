import Foundation

/// Generates Swift symbols for the manually-managed strings in a string catalog, like
/// `xcstringstool generate-symbols --language swift`.
struct StringSymbolGenerator: Sendable {
    var catalog: StringCatalog
    /// The name of the table, i.e. the basename of the catalog.
    var tableName: String

    struct Result: Sendable {
        var source: String
        var diagnostics: [StringCatalogDiagnostic]
    }

    private struct Symbol {
        var key: String
        var name: String
        var comment: String?
        var arguments: [Argument]
    }

    struct Argument {
        /// The argument label, or `nil` for an unlabeled argument.
        var label: String?
        var name: String
        var type: String
        /// The format specifier to interpolate the argument with, if it needs one.
        var specifier: String?
    }

    /// Diagnostics for symbol generation aren't tied to any one language.
    private static let language = "allLocales"

    func generate() -> Result {
        // Only manually-managed strings get symbols: strings extracted from code
        // are already referenced by their keys in code.
        let entries = catalog.strings
            .filter { $0.value.extractionState == "manual" }
            .sorted { $0.key < $1.key }
        guard !entries.isEmpty else {
            return Result(source: "", diagnostics: [])
        }

        var diagnostics: [StringCatalogDiagnostic] = []
        var symbols: [Symbol] = []
        for (key, entry) in entries {
            do throws(Message) {
                let name = try Self.memberName(for: key)
                symbols.append(Symbol(
                    key: key,
                    name: name,
                    comment: entry.comment,
                    arguments: try Self.arguments(for: key, entry, sourceLanguage: catalog.sourceLanguage)
                ))
            } catch {
                diagnostics.append(StringCatalogDiagnostic(error.text, language: Self.language, key: key))
            }
        }

        let keysByName = Dictionary(grouping: symbols, by: \.name).mapValues { $0.map(\.key) }
        symbols.removeAll { symbol in
            let keys = keysByName[symbol.name, default: []]
            guard let other = keys.first(where: { $0 != symbol.key }) else { return false }
            diagnostics.append(StringCatalogDiagnostic(
                """
                This string key would generate the same symbol as “\(other)”. \
                Please change the key or disable symbol generation for this string.
                """,
                language: Self.language,
                key: symbol.key
            ))
            return true
        }

        return Result(source: source(for: symbols), diagnostics: diagnostics)
    }

    // MARK: - Arguments

    /// The arguments that the symbol for a string takes.
    static func arguments(
        for key: String,
        _ entry: StringCatalog.Entry,
        sourceLanguage: String
    ) throws(Message) -> [Argument] {
        enum Found {
            case specifier(FormatSpecifier)
            case substitution(name: String, StringCatalog.Substitution)
        }
        var found: [Int: Found] = [:]

        func scan(_ value: String, _ substitutions: [String: StringCatalog.Substitution]) {
            for (position, specifier) in FormatString(value).positionedSpecifiers {
                switch specifier.kind {
                case .argument:
                    found[position] = found[position] ?? .specifier(specifier)
                case .substitution(let name):
                    guard let substitution = substitutions[name] else { continue }
                    let position = specifier.position ?? substitution.argNum ?? position
                    found[position] = found[position] ?? .substitution(name: name, substitution)
                }
            }
        }

        func scan(_ localization: StringCatalog.Localization, _ substitutions: [String: StringCatalog.Substitution]) {
            if let unit = localization.stringUnit {
                scan(unit.value, substitutions)
            }
            let variations = localization.variations
            for (_, variant) in (variations?.plural ?? [:]).sorted(by: { $0.key < $1.key }) {
                scan(variant, substitutions)
            }
            for (_, variant) in (variations?.device ?? [:]).sorted(by: { $0.key < $1.key }) {
                scan(variant, substitutions)
            }
        }

        // Arguments can be referenced by any language, but prefer the source language's
        // specifiers in case of disagreement.
        let localizations = entry.localizations ?? [:]
        if let source = localizations[sourceLanguage] {
            scan(source, source.substitutions ?? [:])
        } else {
            scan(key, [:])
        }
        for (language, localization) in localizations.sorted(by: { $0.key < $1.key })
        where language != sourceLanguage {
            scan(localization, localization.substitutions ?? [:])
        }

        // Arguments must be numbered 1...n.
        guard found.keys.allSatisfy({ $0 >= 1 }), found.keys.max() ?? 0 == found.count else {
            throw Message("""
            Some argument numbers were skipped. Make sure that each argument number is referenced in the \
            translation of at least one language.
            """)
        }

        return try found.sorted { $0.key < $1.key }.map { position, found throws(Message) in
            switch found {
            case .specifier(let specifier):
                let (type, specifier) = try Self.swiftType(for: specifier)
                return Argument(label: nil, name: "arg\(position)", type: type, specifier: specifier)
            case .substitution(let name, let substitution):
                let text = "%\(substitution.formatSpecifier ?? "lld")"
                let tokens = FormatString(text).tokens
                guard tokens.count == 1, case .specifier(let specifier) = tokens[0] else {
                    throw Message("Unable to create a Swift type from the format specifier “\(text)”.")
                }
                let (type, interpolation) = try Self.swiftType(for: specifier)
                // Substitutions are named like strings (e.g. count_posts -> countPosts).
                let identifier = (try? memberName(for: name)) ?? name
                return Argument(label: identifier, name: identifier, type: type, specifier: interpolation)
            }
        }
    }

    private static func swiftType(
        for specifier: FormatSpecifier
    ) throws(Message) -> (type: String, specifier: String?) {
        let specifier = specifier.positionless
        let type: String? = switch specifier.valueType ?? "" {
        case "@": "String"
        case "d": "Int32"
        case "ld", "lld": "Int"
        case "u": "UInt32"
        case "lu", "llu": "UInt"
        case "f": "Float"
        case "lf", "g": "Double"
        default: nil
        }
        guard let type else {
            throw Message("Unable to create a Swift type from the format specifier “\(specifier)”.")
        }
        return (type, type == "String" ? nil : specifier.description)
    }

    // MARK: - Naming

    private static let keywords: Set<String> = [
        "Any", "Self", "_", "as", "associatedtype", "await", "borrowing", "break", "case", "catch", "class",
        "consuming", "continue", "default", "defer", "deinit", "do", "else", "enum", "extension", "fallthrough",
        "false", "fileprivate", "for", "func", "guard", "if", "import", "in", "init", "inout", "internal", "is",
        "let", "nil", "nonisolated", "open", "operator", "precedencegroup", "private", "protocol", "public",
        "repeat", "rethrows", "return", "static", "struct", "subscript", "super", "switch", "throw", "throws",
        "true", "try", "typealias", "var", "where", "while",
    ]

    /// Names that can't be used as static members, even when escaped.
    private static let reservedNames: Set<String> = ["self", "Type", "Protocol"]

    static func memberName(for key: String) throws(Message) -> String {
        if reservedNames.contains(key) {
            throw .reservedName
        }
        if keywords.contains(key) {
            return "`\(key)`"
        }
        guard !key.isEmpty else {
            throw Message("Unable to derive a symbol name from this key.")
        }
        // Format specifiers don't contribute to the name.
        let text = FormatString(key).tokens.map {
            if case .literal(let text) = $0 { text } else { " " }
        }.joined()
        let words = identifierWords(in: text)
        let hasLeadingUnderscore = key.hasPrefix("_")
        guard !words.isEmpty || hasLeadingUnderscore else {
            throw Message(
                "Unable to derive a symbol name from this key. It only contains characters that are invalid in Swift."
            )
        }

        // lowerCamelCase, treating a leading underscore as an empty first word.
        var name = hasLeadingUnderscore ? "_" : ""
        for (index, word) in words.enumerated() {
            name += index == 0 && !hasLeadingUnderscore ? lowercasingFirstWord(word) : capitalizingWord(word)
        }
        // e.g. "SELF" becomes "self".
        if reservedNames.contains(name) {
            throw .reservedName
        }
        return escaped(name)
    }

    static func typeName(forTable table: String) -> String {
        if keywords.contains(table) {
            return "`\(table)`"
        }
        let words = identifierWords(in: table)
        var name = words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
        if table.hasPrefix("_") || name.isEmpty {
            name = "_" + name
        }
        return escaped(name)
    }

    private static func escaped(_ name: String) -> String {
        if let first = name.first, isDigitLike(first) {
            return "_" + name
        }
        return keywords.contains(name) ? "`\(name)`" : name
    }

    /// Splits a key into the words that make up its symbol name.
    ///
    /// Words are separated by any characters that can't appear in an identifier,
    /// and by transitions from digits (or `$`) to other characters. Apostrophes are dropped.
    private static func identifierWords(in string: String) -> [String] {
        var words: [String] = []
        var current = ""
        for character in string {
            if character == "'" || character == "’" {
                continue
            }
            guard isIdentifierCharacter(character) else {
                if !current.isEmpty {
                    words.append(current)
                    current = ""
                }
                continue
            }
            if let last = current.last, isDigitLike(last), !isDigitLike(character) {
                words.append(current)
                current = ""
            }
            current.append(character)
        }
        if !current.isEmpty {
            words.append(current)
        }
        return words
    }

    /// Characters that can appear in an identifier, but not at the start of one.
    private static func isDigitLike(_ character: Character) -> Bool {
        character.isNumber || character == "$"
    }

    private static func isIdentifierCharacter(_ character: Character) -> Bool {
        if character.isLetter || isDigitLike(character) {
            return true
        }
        guard let scalar = character.unicodeScalars.first else { return false }
        return scalar.properties.generalCategory == .otherSymbol || (!scalar.isASCII && scalar.properties.isEmoji)
    }

    /// Whether a word is an initialism like `URL` (as opposed to `Url` or `url`).
    private static func startsWithInitialism(_ word: String) -> Bool {
        let prefix = Array(word.prefix(2))
        return prefix.count == 2 && prefix.allSatisfy(\.isUppercase)
    }

    private static func lowercasingFirstWord(_ word: String) -> String {
        startsWithInitialism(word) ? word.lowercased() : word.prefix(1).lowercased() + word.dropFirst()
    }

    private static func capitalizingWord(_ word: String) -> String {
        let rest = startsWithInitialism(word) ? word.dropFirst().lowercased() : String(word.dropFirst())
        return word.prefix(1).uppercased() + rest
    }

    struct Message: Error {
        var text: String
        init(_ text: String) { self.text = text }

        static let reservedName = Message("This key is too close to a reserved keyword in Swift. Please rename the key.")
    }

    // MARK: - Output

    private func source(for symbols: [Symbol]) -> String {
        let fileName = "\(tableName).xcstrings"
        let isDefaultTable = tableName == "Localizable"
        let indent = isDefaultTable ? "    " : "        "

        let members = symbols.map { symbol in
            var lines: [String] = []
            lines.append("\(indent)/**")
            if let comment = symbol.comment, !comment.isEmpty {
                // Like Xcode, we don't indent subsequent lines of multi-line comments.
                lines.append("\(indent) \(Self.sanitizeComment(comment))")
                lines.append("\(indent) ")
            }
            lines.append(
                "\(indent) Localized string for key “\(Self.sanitizeComment(symbol.key))” in table “\(fileName)”."
            )
            lines.append("\(indent) */")

            let key = Self.stringLiteral(symbol.key)
            let table = Self.stringLiteral(tableName)
            if symbol.arguments.isEmpty {
                lines.append("\(indent)static var \(symbol.name): LocalizedStringResource {")
                lines.append(
                    "\(indent)    LocalizedStringResource(\(key), table: \(table), bundle: resourceBundleDescription)"
                )
            } else {
                let parameters = symbol.arguments
                    .map { argument in
                        let label = argument.label.map { $0 == argument.name ? "" : "\($0) " } ?? "_ "
                        return "\(label)\(argument.name): \(argument.type)"
                    }
                    .joined(separator: ", ")
                let defaultValue = symbol.arguments.map { argument in
                    if let specifier = argument.specifier {
                        "\\(\(argument.name), specifier: \(Self.stringLiteral(specifier)))"
                    } else {
                        "\\(\(argument.name))"
                    }
                }.joined()
                lines.append("\(indent)static func \(symbol.name)(\(parameters)) -> LocalizedStringResource {")
                lines.append("""
                \(indent)    LocalizedStringResource(\(key), defaultValue: "\(defaultValue)", \
                table: \(table), bundle: resourceBundleDescription)
                """)
            }
            lines.append("\(indent)}")
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")

        let body = if isDefaultTable {
            members
        } else {
            """
                /// Namespace for strings in file “\(fileName)”.
                enum \(Self.typeName(forTable: tableName)) {
            \(members)
                }
            """
        }

        // Xcode's header has trailing whitespace on its first and last lines.
        return """
        //\u{20}
        // GeneratedStringSymbols_\(tableName).swift
        // Auto-Generated symbols for localized strings defined in “\(fileName)”.
        //\u{20}

        import Foundation

        #if SWIFT_PACKAGE
        private nonisolated let resourceBundle = Foundation.Bundle.module
        @available(macOS 13, iOS 16, tvOS 16, watchOS 9, *)
        private nonisolated let resourceBundleDescription = \
        LocalizedStringResource.BundleDescription.atURL(resourceBundle.bundleURL)
        #else

        private class ResourceBundleClass {}
        @available(macOS 13, iOS 16, tvOS 16, watchOS 9, *)
        private nonisolated let resourceBundleDescription = \
        LocalizedStringResource.BundleDescription.forClass(ResourceBundleClass.self)
        #endif

        @available(macOS 13, iOS 16, tvOS 16, watchOS 9, *)
        nonisolated extension LocalizedStringResource {
        \(body)
        }
        """
    }

    /// Prevents text from terminating the doc comment it's placed in, or opening a
    /// nested comment (which would leave the doc comment unterminated).
    private static func sanitizeComment(_ text: String) -> String {
        text.replacingOccurrences(of: "*/", with: "* /").replacingOccurrences(of: "/*", with: "/ *")
    }

    private static func stringLiteral(_ string: String) -> String {
        var literal = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\\": literal += "\\\\"
            case "\"": literal += "\\\""
            case "\n": literal += "\\n"
            case "\r": literal += "\\r"
            case "\t": literal += "\\t"
            case "\0": literal += "\\0"
            case _ where scalar.value < 0x20 || scalar.value == 0x7F:
                literal += "\\u{\(String(scalar.value, radix: 16))}"
            default:
                literal.unicodeScalars.append(scalar)
            }
        }
        return literal + "\""
    }
}
