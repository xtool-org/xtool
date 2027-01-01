import Foundation

/// Compiles a string catalog into `.strings` and `.stringsdict` files, like
/// `xcstringstool compile`.
struct StringCatalogCompiler: Sendable {
    typealias Localization = StringCatalog.Localization

    var catalog: StringCatalog
    /// The name of the table, i.e. the basename of the catalog.
    var tableName: String
    /// The languages to compile, or `nil` to compile all of them.
    var languages: Set<String>?
    /// Whether to include source-language strings whose values come from source code.
    var forceBuildAllStrings = false

    struct Table: Sendable {
        var strings: [String: StringsPropertyList] = [:]
        var stringsdict: [String: StringsPropertyList] = [:]
        // Files that a string would have gone into if it compiled successfully. This
        // keeps the result of `--dry-run` independent of whether compilation succeeds.
        fileprivate var wantsStrings = false
        fileprivate var wantsStringsdict = false
    }

    struct Result: Sendable {
        var tableName: String
        /// The compiled tables, keyed by language.
        var tables: [String: Table] = [:]
        var diagnostics: [StringCatalogDiagnostic] = []

        /// The files that compilation produces, keyed by path relative to the output directory.
        var files: [String: StringsPropertyList] {
            var files: [String: StringsPropertyList] = [:]
            for (language, table) in tables {
                if table.wantsStrings || !table.strings.isEmpty {
                    files["\(language).lproj/\(tableName).strings"] = .dictionary(table.strings)
                }
                if table.wantsStringsdict || !table.stringsdict.isEmpty {
                    files["\(language).lproj/\(tableName).stringsdict"] = .dictionary(table.stringsdict)
                }
            }
            return files
        }
    }

    func compile() -> Result {
        var result = Result(tableName: tableName)
        var catalogLanguages: Set = [catalog.sourceLanguage]
        for entry in catalog.strings.values {
            catalogLanguages.formUnion(entry.localizations?.keys ?? [:].keys)
        }
        // Languages become directory names, so they mustn't be able to escape the
        // output directory. (xcstringstool doesn't check this.)
        for language in catalogLanguages where language.isEmpty || language.contains("/") {
            catalogLanguages.remove(language)
            result.diagnostics.append(StringCatalogDiagnostic("Invalid language code '\(language)'"))
        }

        for (key, entry) in catalog.strings.sorted(by: { $0.key < $1.key }) {
            let needsFallbacks = needsFallbacks(key, entry)
            for language in catalogLanguages.sorted() where self.languages?.contains(language) ?? true {
                guard let localization = localization(of: key, entry, in: language) else {
                    if needsFallbacks, language != catalog.sourceLanguage {
                        result.tables[language, default: Table()].strings[key] = .string(key)
                    }
                    continue
                }
                // Variations take precedence over sets, which take precedence over units.
                if localization.variations == nil, let set = localization.stringSet {
                    compile(set, key: key, language: language, into: &result)
                    continue
                }
                let context = Context(key: key, language: language, substitutions: localization.substitutions ?? [:])
                // Mutate the table in place: copying it out would copy its dictionaries
                // for every string, which is quadratic.
                do {
                    let (string, rule) = try compile(localization, context)
                    result.tables[language, default: Table()].strings[key] = string.map { .string($0) }
                    result.tables[language, default: Table()].stringsdict[key] = rule
                } catch let diagnostic as StringCatalogDiagnostic {
                    result.diagnostics.append(diagnostic)
                    let (strings, stringsdict) = Self.destinations(of: localization, context)
                    if strings { result.tables[language, default: Table()].wantsStrings = true }
                    if stringsdict { result.tables[language, default: Table()].wantsStringsdict = true }
                } catch {
                    result.diagnostics.append(StringCatalogDiagnostic("\(error)", language: language, key: key))
                }
            }
        }
        return result
    }

    /// Compiles a set of App Shortcuts phrases into a `.strings` value per phrase. These
    /// use indexed keys even if there's only one phrase.
    private func compile(
        _ set: StringCatalog.StringSet,
        key: String,
        language: String,
        into result: inout Result
    ) {
        for (index, value) in set.values.enumerated() {
            let indexedKey = "#!SET#!_\(key)[\(index)]"
            if let other = catalog.strings[indexedKey], localization(of: indexedKey, other, in: language) != nil {
                result.diagnostics.append(StringCatalogDiagnostic(
                    "String key '\(indexedKey)' conflicts with compiled set element for '\(key)'",
                    language: language,
                    key: indexedKey
                ))
            }
            result.tables[language, default: Table()].strings[indexedKey] = .string(value)
        }
    }

    /// Whether untranslated languages need a placeholder for this string.
    ///
    /// The symbols generated for manual strings with arguments use the arguments alone
    /// as the default value, so xcstringstool maps the key to itself in every language
    /// without a translation rather than letting lookups fall back to that value.
    private func needsFallbacks(_ key: String, _ entry: StringCatalog.Entry) -> Bool {
        guard entry.extractionState == "manual" else { return false }
        let arguments = try? StringSymbolGenerator.arguments(for: key, entry, sourceLanguage: catalog.sourceLanguage)
        return !(arguments ?? []).isEmpty
    }

    /// The localization to compile for `key` in `language`, if any.
    private func localization(
        of key: String,
        _ entry: StringCatalog.Entry,
        in language: String
    ) -> Localization? {
        let localization = entry.localizations?[language]
        guard language == catalog.sourceLanguage else { return localization }

        // Strings extracted from source code already have their source-language value
        // in code, so they only need to be built if a value was explicitly provided.
        let alwaysBuild = forceBuildAllStrings || entry.isManuallyManaged
        guard let localization else {
            return alwaysBuild ? Localization(stringUnit: .init(value: key)) : nil
        }
        let state = localization.stringSet?.state ?? localization.stringUnit?.state
        if !alwaysBuild, localization.variations == nil, state == "new" {
            return nil
        }
        return localization
    }

    fileprivate struct Context {
        var key: String
        var language: String
        var substitutions: [String: StringCatalog.Substitution]

        /// Whether a value references any of the localization's substitutions.
        func referencesSubstitutions(_ value: String) -> Bool {
            FormatString(value).specifiers.contains {
                if case .substitution(let name) = $0.kind { substitutions[name] != nil } else { false }
            }
        }

        func error(_ message: String, path: String? = nil) -> StringCatalogDiagnostic {
            StringCatalogDiagnostic(message, language: language, key: path.map { "\(key)|==|\($0)" } ?? key)
        }
    }

    /// Compiles a top-level localization into a `.strings` value and/or a `.stringsdict` rule.
    private func compile(
        _ localization: Localization,
        _ context: Context
    ) throws -> (string: String?, rule: StringsPropertyList?) {
        if let device = localization.variations?.device {
            var fallback: String?
            var rules: [String: StringsPropertyList] = [:]
            for (name, variant) in device {
                if name == "other" {
                    // The fallback goes in the .strings file, so it can't vary any further.
                    guard variant.variations == nil,
                          let unit = variant.stringUnit,
                          !context.referencesSubstitutions(unit.value)
                    else {
                        throw context.error("Fallback value cannot be further varied", path: "device.other")
                    }
                    fallback = unit.value
                } else {
                    rules[name] = try compileVariant(variant, context, path: "device.\(name)")
                }
            }
            let rule: StringsPropertyList? = rules.isEmpty
                ? nil
                : .dictionary(["NSStringDeviceSpecificRuleType": .dictionary(rules)])
            return (fallback, rule)
        }

        if let plural = localization.variations?.plural {
            return (nil, .dictionary(try pluralRule(plural, context, path: "plural")))
        }

        if let unit = localization.stringUnit {
            if context.referencesSubstitutions(unit.value) {
                return (nil, .dictionary(try substitutionRules(FormatString(unit.value), context)))
            }
            return (unit.value, nil)
        }

        return (nil, nil)
    }

    /// Compiles one case of a device variation.
    private func compileVariant(
        _ variant: Localization,
        _ context: Context,
        path: String
    ) throws -> StringsPropertyList {
        if variant.variations?.device != nil {
            throw context.error("Device variations cannot be nested", path: path)
        }
        if let plural = variant.variations?.plural {
            return .dictionary(try pluralRule(plural, context, path: "\(path).plural"))
        }
        guard let unit = variant.stringUnit else {
            throw context.error("Variation is missing a value", path: path)
        }
        if context.referencesSubstitutions(unit.value) {
            return .dictionary(try substitutionRules(FormatString(unit.value), context))
        }
        return .string(unit.value)
    }

    /// Builds a stringsdict entry for a plural variation, inferring which argument
    /// selects the plural category from the format specifiers in each case.
    private func pluralRule(
        _ cases: [String: Localization],
        _ context: Context,
        path: String
    ) throws -> [String: StringsPropertyList] {
        var formats: [(category: String, value: String, format: FormatString)] = []
        for (category, variant) in cases.sorted(by: { $0.key < $1.key }) {
            guard variant.variations == nil, let unit = variant.stringUnit else {
                throw context.error("Plural variations cannot be further varied", path: "\(path).\(category)")
            }
            let format = FormatString(unit.value)
            if context.referencesSubstitutions(unit.value) {
                throw context.error(
                    "Plural variations cannot reference substitutions",
                    path: "\(path).\(category)"
                )
            }
            formats.append((category, unit.value, format))
        }

        var numeric: [Int: FormatSpecifier] = [:]
        for (_, _, format) in formats {
            for (position, specifier) in format.positionedSpecifiers where specifier.isNumeric {
                numeric[position] = numeric[position] ?? specifier
            }
        }

        guard numeric.count <= 1 else {
            throw context.error(
                "Cannot infer format specifier for string group because more than one numerical specifier was found"
            )
        }
        guard let (position, specifier) = numeric.first, let valueType = specifier.valueType else {
            throw context.error("""
            Plural variation requires referencing the number in the string. To maintain grammatical correctness \
            for strings that do not reference the number of items, use separate top-level strings for one and \
            greater than one.
            """)
        }

        // The plural rule consumes the first argument unless told otherwise, in which
        // case every argument in the variations needs an explicit position too.
        let needsExplicitPositions = position != 1
        var rule: [String: StringsPropertyList] = [
            "NSStringFormatSpecTypeKey": .string("NSStringPluralRuleType"),
            "NSStringFormatValueTypeKey": .string(valueType),
        ]
        for (category, value, format) in formats {
            rule[category] = .string(needsExplicitPositions ? format.withExplicitPositions : value)
        }
        return [
            "NSStringLocalizedFormatKey": .string(needsExplicitPositions ? "%\(position)$#@value@" : "%#@value@"),
            "value": .dictionary(rule),
        ]
    }

    /// Builds a stringsdict entry for a string that references substitutions (`%#@name@`).
    private func substitutionRules(
        _ format: FormatString,
        _ context: Context
    ) throws -> [String: StringsPropertyList] {
        var rules: [String: StringsPropertyList] = [:]
        var formatKey = ""
        for token in format.tokens {
            switch token {
            case .literal(let text):
                formatKey += text
            case .specifier(var specifier):
                // References to undefined substitutions are left as-is.
                if case .substitution(let name) = specifier.kind, let substitution = context.substitutions[name] {
                    if specifier.position == nil {
                        specifier.position = substitution.argNum
                    }
                    rules[name] = .dictionary(try substitutionRule(name, substitution, context))
                }
                formatKey += specifier.description
            }
        }
        rules["NSStringLocalizedFormatKey"] = .string(formatKey)
        return rules
    }

    private func substitutionRule(
        _ name: String,
        _ substitution: StringCatalog.Substitution,
        _ context: Context
    ) throws -> [String: StringsPropertyList] {
        guard let plural = substitution.variations?.plural, !plural.isEmpty else {
            throw context.error("Substitution '\(name)' must vary by plural")
        }
        let specifier = try substitution.specifier(name: name, context: context)
        var argument = specifier
        argument.position = substitution.argNum

        var rule: [String: StringsPropertyList] = [
            "NSStringFormatSpecTypeKey": .string("NSStringPluralRuleType"),
            "NSStringFormatValueTypeKey": .string(specifier.valueType ?? "lld"),
        ]
        for (category, variant) in plural {
            guard variant.variations == nil, let unit = variant.stringUnit else {
                throw context.error(
                    "Plural variations cannot be further varied",
                    path: "substitutions.\(name).plural.\(category)"
                )
            }
            rule[category] = .string(unit.value.replacingOccurrences(of: "%arg", with: argument.description))
        }
        return rule
    }

    /// Which output files a localization contributes to. Mirrors `compile(_:_:)`,
    /// but doesn't validate anything.
    private static func destinations(
        of localization: Localization,
        _ context: Context
    ) -> (strings: Bool, stringsdict: Bool) {
        if let device = localization.variations?.device {
            return (device["other"] != nil, device.keys.contains { $0 != "other" })
        }
        if localization.variations?.plural != nil {
            return (false, true)
        }
        if let unit = localization.stringUnit {
            let usesSubstitutions = context.referencesSubstitutions(unit.value)
            return (!usesSubstitutions, usesSubstitutions)
        }
        return (false, false)
    }
}

extension StringCatalog.Substitution {
    /// The format specifier that `%arg` stands for in this substitution's variations.
    fileprivate func specifier(name: String, context: StringCatalogCompiler.Context) throws -> FormatSpecifier {
        let text = formatSpecifier ?? "lld"
        let tokens = FormatString("%\(text)").tokens
        guard tokens.count == 1, case .specifier(let specifier) = tokens[0] else {
            throw context.error("Substitution '\(name)' has an invalid format specifier '\(text)'")
        }
        return specifier
    }
}

extension StringCatalog.StringUnit {
    init(value: String) {
        self.init(state: nil, value: value)
    }
}
