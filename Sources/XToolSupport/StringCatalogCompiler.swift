import Foundation
import XUtils

struct StringCatalog: Decodable, Sendable {
    let sourceLanguage: String
    let strings: [String: StringEntry]
    let version: String

    struct StringEntry: Decodable, Sendable {
        let extractionState: String?
        let shouldTranslate: Bool?
        let localizations: [String: Localization]?
    }

    struct Localization: Decodable, Sendable {
        let stringUnit: StringUnit?
        let variations: Variations?
        let substitutions: [String: Substitution]?
    }

    struct StringUnit: Decodable, Sendable {
        let state: String
        let value: String
    }

    struct Variations: Decodable, Sendable {
        let plural: [String: Localization]?
        let device: [String: Localization]?
    }

    struct Substitution: Decodable, Sendable {
        let argNum: Int?
        let formatSpecifier: String
        let variations: Variations?
    }
}

enum StringCatalogCompiler {
    struct OutputFile: Equatable, Sendable {
        let relativePath: String
        let data: Data
    }

    struct CompilationResult: Equatable, Sendable {
        let outputs: [OutputFile]
        let warnings: [String]
    }

    static func decode(_ data: Data) throws -> StringCatalog {
        let catalog = try JSONDecoder().decode(StringCatalog.self, from: data)
        guard catalog.version.hasPrefix("1.") else {
            throw Console.Error("Unsupported string catalog version '\(catalog.version)'")
        }
        return catalog
    }

    static func validatePathComponent(_ component: String, kind: String) throws {
        guard !component.isEmpty,
              component != ".",
              component != "..",
              !component.contains("/"),
              !component.contains("\\"),
              !component.contains("\0")
        else {
            throw Console.Error("Invalid \(kind) '\(component)'")
        }
    }

    static func compile(
        _ catalog: StringCatalog,
        tableName: String,
        languages requestedLanguages: [String] = [],
        forceBuildAllStrings: Bool = false
    ) throws -> CompilationResult {
        try validatePathComponent(tableName, kind: "table name")
        try validatePathComponent(catalog.sourceLanguage, kind: "sourceLanguage")
        for language in requestedLanguages {
            try validatePathComponent(language, kind: "language identifier")
        }

        guard !catalog.strings.isEmpty else {
            return CompilationResult(outputs: [], warnings: [])
        }

        let targetLanguages = try resolveTargetLanguages(
            catalog: catalog,
            requestedLanguages: requestedLanguages
        )
        var outputs: [OutputFile] = []
        var warnings: [String] = []

        for language in targetLanguages {
            let compiled = compileLanguage(
                language,
                catalog: catalog,
                forceBuildAllStrings: forceBuildAllStrings
            )
            warnings.append(contentsOf: compiled.warnings)

            if !compiled.strings.isEmpty {
                let data = try PropertyListSerialization.data(
                    fromPropertyList: compiled.strings,
                    format: .xml,
                    options: 0
                )
                outputs.append(OutputFile(relativePath: "\(language).lproj/\(tableName).strings", data: data))
            }

            if !compiled.stringsdict.isEmpty {
                let rawDict = compiled.stringsdict.mapValues { $0.propertyListRepresentation }
                let data = try PropertyListSerialization.data(
                    fromPropertyList: rawDict,
                    format: .xml,
                    options: 0
                )
                outputs.append(OutputFile(relativePath: "\(language).lproj/\(tableName).stringsdict", data: data))
            }
        }

        return CompilationResult(outputs: outputs, warnings: warnings)
    }

    private static func resolveTargetLanguages(
        catalog: StringCatalog,
        requestedLanguages: [String]
    ) throws -> [String] {
        if !requestedLanguages.isEmpty {
            return Array(Set(requestedLanguages)).sorted()
        }
        var all: Set<String> = [catalog.sourceLanguage]
        for entry in catalog.strings.values {
            for language in entry.localizations?.keys ?? [:].keys {
                try validatePathComponent(language, kind: "language identifier")
                all.insert(language)
            }
        }
        return all.sorted()
    }

    private struct LanguageOutput {
        var strings: [String: String] = [:]
        var stringsdict: [String: StringsdictRule] = [:]
        var warnings: [String] = []
    }

    private enum StringsdictRule {
        case plural(formatKey: String, variable: String, valueType: String, forms: [String: String])
        case substitutions(formatKey: String, rules: [String: (valueType: String, forms: [String: String])])
        case device([String: String])

        var propertyListRepresentation: [String: Any] {
            switch self {
            case .plural(let formatKey, let variable, let valueType, let forms):
                var rule: [String: Any] = [
                    "NSStringFormatSpecTypeKey": "NSStringPluralRuleType",
                    "NSStringFormatValueTypeKey": valueType,
                ]
                for (form, value) in forms {
                    rule[form] = value
                }
                return [
                    "NSStringLocalizedFormatKey": formatKey,
                    variable: rule,
                ]
            case .substitutions(let formatKey, let rules):
                var dict: [String: Any] = ["NSStringLocalizedFormatKey": formatKey]
                for (name, ruleData) in rules {
                    var rule: [String: Any] = [
                        "NSStringFormatSpecTypeKey": "NSStringPluralRuleType",
                        "NSStringFormatValueTypeKey": ruleData.valueType,
                    ]
                    for (form, value) in ruleData.forms {
                        rule[form] = value
                    }
                    dict[name] = rule
                }
                return dict
            case .device(let variants):
                return ["NSStringDeviceSpecificRuleType": variants]
            }
        }
    }

    private static func compileLanguage(
        _ language: String,
        catalog: StringCatalog,
        forceBuildAllStrings: Bool
    ) -> LanguageOutput {
        let isSource = language == catalog.sourceLanguage
        var output = LanguageOutput()

        for key in catalog.strings.keys.sorted() {
            guard let entry = catalog.strings[key] else { continue }
            if entry.shouldTranslate == false, !isSource {
                continue
            }
            let sourceLocalization = entry.localizations?[catalog.sourceLanguage]
            guard let localization = entry.localizations?[language] else {
                if isSource {
                    output.strings[key] = key
                }
                continue
            }
            let context = CompileContext(
                key: key,
                language: language,
                sourceLocalization: sourceLocalization,
                isSource: isSource,
                forceBuildAllStrings: forceBuildAllStrings
            )
            compileEntry(context: context, localization: localization, output: &output)
        }
        return output
    }

    private struct CompileContext {
        let key: String
        let language: String
        let sourceLocalization: StringCatalog.Localization?
        let isSource: Bool
        let forceBuildAllStrings: Bool
    }

    private static func isIncluded(state: String, isSource: Bool, forceBuildAll: Bool) -> Bool {
        isSource || forceBuildAll || state != "new"
    }

    private static func compileEntry(
        context: CompileContext,
        localization: StringCatalog.Localization,
        output: inout LanguageOutput
    ) {
        if let deviceVariants = localization.variations?.device, !deviceVariants.isEmpty {
            compileDeviceEntry(
                context: context,
                deviceVariants: deviceVariants,
                baseSubstitutions: localization.substitutions,
                output: &output
            )
            return
        }

        if let pluralVariants = localization.variations?.plural, !pluralVariants.isEmpty {
            if let rule = compileTopLevelPlural(
                context: context,
                pluralVariants: pluralVariants,
                warnings: &output.warnings
            ) {
                output.stringsdict[context.key] = rule
            }
            return
        }

        compileLeafEntry(context: context, localization: localization, output: &output)
    }

    private static func compileLeafEntry(
        context: CompileContext,
        localization: StringCatalog.Localization,
        output: inout LanguageOutput
    ) {
        guard let unit = localization.stringUnit,
              isIncluded(
                  state: unit.state,
                  isSource: context.isSource,
                  forceBuildAll: context.forceBuildAllStrings
              )
        else { return }

        let referenced = FormatSpecifier.referencedSubstitutions(in: unit.value)
        if referenced.isEmpty {
            output.strings[context.key] = unit.value
            return
        }

        let activeSubstitutions = (localization.substitutions ?? [:]).filter { referenced.contains($0.key) }
        for name in referenced.sorted() where activeSubstitutions[name] == nil {
            output.warnings.append(
                "Referencing undefined substitution '\(name)' (\(context.language): \(context.key))"
            )
            return
        }

        let explicitArgNums = activeSubstitutions.compactMapValues(\.argNum)
        let rewritten = FormatSpecifier.rewritePositional(unit.value, substitutionArgNums: explicitArgNums)
        var rules: [String: (valueType: String, forms: [String: String])] = [:]

        for name in referenced.sorted() {
            guard let sub = activeSubstitutions[name],
                  let plural = sub.variations?.plural,
                  let resolvedArgNum = rewritten.substitutionPositions[name]
            else {
                output.warnings.append(
                    "Substitution '\(name)' is missing plural variations (\(context.language): \(context.key))"
                )
                return
            }
            let forms = collectPluralForms(
                plural,
                context: context,
                warnings: &output.warnings
            ) { value in
                FormatSpecifier.rewriteSubstitutionBranch(
                    value,
                    argNum: resolvedArgNum,
                    formatSpecifier: sub.formatSpecifier
                )
            }
            guard let forms else { return }
            rules[name] = (valueType: sub.formatSpecifier, forms: forms)
        }

        output.stringsdict[context.key] = .substitutions(formatKey: rewritten.format, rules: rules)
    }

    private static func compileDeviceEntry(
        context: CompileContext,
        deviceVariants: [String: StringCatalog.Localization],
        baseSubstitutions: [String: StringCatalog.Substitution]?,
        output: inout LanguageOutput
    ) {
        let hasNestedRules = deviceVariants.values.contains { variant in
            if variant.variations != nil { return true }
            if let subs = variant.substitutions, !subs.isEmpty { return true }
            if let value = variant.stringUnit?.value,
               !FormatSpecifier.referencedSubstitutions(in: value).isEmpty {
                return true
            }
            return false
        }

        if hasNestedRules {
            compileNestedDeviceVariant(
                context: context,
                deviceVariants: deviceVariants,
                baseSubstitutions: baseSubstitutions,
                output: &output
            )
            return
        }

        var concreteDevices: [String: String] = [:]
        for device in deviceVariants.keys.sorted() {
            guard let unit = deviceVariants[device]?.stringUnit,
                  isIncluded(
                      state: unit.state,
                      isSource: context.isSource,
                      forceBuildAll: context.forceBuildAllStrings
                  )
            else { continue }
            if device == "other" {
                output.strings[context.key] = unit.value
            } else {
                concreteDevices[device] = unit.value
            }
        }
        if !concreteDevices.isEmpty {
            output.stringsdict[context.key] = .device(concreteDevices)
        }
    }

    private static func compileNestedDeviceVariant(
        context: CompileContext,
        deviceVariants: [String: StringCatalog.Localization],
        baseSubstitutions: [String: StringCatalog.Substitution]?,
        output: inout LanguageOutput
    ) {
        let preferred = ["iphone", "other", "ipad"]
        let remaining = deviceVariants.keys.filter { !preferred.contains($0) }.sorted()
        for deviceKey in preferred + remaining {
            guard let variant = deviceVariants[deviceKey],
                  hasIncludedContent(
                      variant,
                      isSource: context.isSource,
                      forceBuildAll: context.forceBuildAllStrings
                  )
            else { continue }

            output.warnings.append(
                "Device variations with plurals or substitutions are not supported in .stringsdict; "
                    + "compiling '\(deviceKey)' variant only (\(context.language): \(context.key))"
            )
            let mergedSubs = (baseSubstitutions ?? [:]).merging(
                variant.substitutions ?? [:]
            ) { _, variantValue in variantValue }
            let flattened = StringCatalog.Localization(
                stringUnit: variant.stringUnit,
                variations: variant.variations,
                substitutions: mergedSubs.isEmpty ? nil : mergedSubs
            )
            compileEntry(context: context, localization: flattened, output: &output)
            return
        }
    }

    private static func hasIncludedContent(
        _ localization: StringCatalog.Localization,
        isSource: Bool,
        forceBuildAll: Bool
    ) -> Bool {
        if let unit = localization.stringUnit {
            return isIncluded(state: unit.state, isSource: isSource, forceBuildAll: forceBuildAll)
        }
        if let plural = localization.variations?.plural {
            return plural.values.contains {
                guard let unit = $0.stringUnit else { return false }
                return isIncluded(state: unit.state, isSource: isSource, forceBuildAll: forceBuildAll)
            }
        }
        return false
    }

    private static func compileTopLevelPlural(
        context: CompileContext,
        pluralVariants: [String: StringCatalog.Localization],
        warnings: inout [String]
    ) -> StringsdictRule? {
        let countSpec = inferPluralCountSpecifier(
            key: context.key,
            pluralVariants: pluralVariants,
            sourceLocalization: context.sourceLocalization
        )
        let forms = collectPluralForms(
            pluralVariants,
            context: context,
            warnings: &warnings
        ) { value in
            FormatSpecifier.rewritePositional(value, substitutionArgNums: [:]).format
        }
        guard let forms else { return nil }
        let formatKey = countSpec.position == 1 ? "%#@value@" : "%\(countSpec.position)$#@value@"
        return .plural(
            formatKey: formatKey,
            variable: "value",
            valueType: countSpec.valueType,
            forms: forms
        )
    }

    private static func collectPluralForms(
        _ pluralVariants: [String: StringCatalog.Localization],
        context: CompileContext,
        warnings: inout [String],
        transform: (String) -> String
    ) -> [String: String]? {
        var forms: [String: String] = [:]
        for form in pluralVariants.keys.sorted() {
            guard let branch = pluralVariants[form] else { continue }
            if branch.variations != nil || !(branch.substitutions?.isEmpty ?? true) {
                warnings.append(
                    "Nested variations in plural case '\(form)' are not supported (\(context.language): \(context.key))"
                )
                continue
            }
            guard let unit = branch.stringUnit,
                  isIncluded(
                      state: unit.state,
                      isSource: context.isSource,
                      forceBuildAll: context.forceBuildAllStrings
                  )
            else { continue }
            forms[form] = transform(unit.value)
        }
        guard forms["other"] != nil else { return nil }
        return forms
    }

    private static func inferPluralCountSpecifier(
        key: String,
        pluralVariants: [String: StringCatalog.Localization],
        sourceLocalization: StringCatalog.Localization?
    ) -> (position: Int, valueType: String) {
        if let fromKey = FormatSpecifier.firstNumericSpecifier(in: key) {
            return fromKey
        }
        if let sourcePlural = sourceLocalization?.variations?.plural,
           let fromSource = firstNumericSpecifier(inPluralMap: sourcePlural) {
            return fromSource
        }
        if let fromBranches = firstNumericSpecifier(inPluralMap: pluralVariants) {
            return fromBranches
        }
        return (position: 1, valueType: "lld")
    }

    private static func firstNumericSpecifier(
        inPluralMap map: [String: StringCatalog.Localization]
    ) -> (position: Int, valueType: String)? {
        let orderedKeys = (map["other"] != nil ? ["other"] : [])
            + map.keys.filter { $0 != "other" }.sorted()
        for form in orderedKeys {
            if let value = map[form]?.stringUnit?.value,
               let match = FormatSpecifier.firstNumericSpecifier(in: value) {
                return match
            }
        }
        return nil
    }
}

enum FormatSpecifier {
    private enum Width {
        case fixed(String)
        case dynamic(position: Int?)
    }

    private enum Precision {
        case fixed(String)
        case dynamic(position: Int?)
    }

    private enum Kind {
        case standard(length: String, conversion: Character)
        case substitution(name: String)
        case argPlaceholder
    }

    private struct ParsedSpecifier {
        let explicitPosition: Int?
        let flags: String
        let width: Width?
        let precision: Precision?
        let kind: Kind
    }

    private enum Token {
        case literal(String)
        case specifier(ParsedSpecifier)
    }

    private static let flagChars: Set<Character> = ["#", "0", "-", " ", "+", "'"]
    private static let conversionChars: Set<Character> = [
        "@", "d", "D", "i", "u", "U", "o", "O", "x", "X",
        "f", "F", "e", "E", "g", "G", "a", "A", "c", "C", "s", "S", "p", "n",
    ]
    private static let numericConversions: Set<Character> = [
        "d", "D", "i", "u", "U", "o", "O", "x", "X",
        "f", "F", "e", "E", "g", "G", "a", "A",
    ]
    private static let lengthPrefixes = ["hh", "ll", "h", "l", "q", "L", "z", "t", "j"]

    static func referencedSubstitutions(in format: String) -> Set<String> {
        tokenize(format, allowArgPlaceholder: false).reduce(into: Set<String>()) { result, token in
            if case .specifier(let spec) = token, case .substitution(let name) = spec.kind {
                result.insert(name)
            }
        }
    }

    static func firstNumericSpecifier(in format: String) -> (position: Int, valueType: String)? {
        let tokens = tokenize(format, allowArgPlaceholder: false)
        var used = collectUsedPositions(in: tokens)
        var nextArg = 1
        for token in tokens {
            guard case .specifier(let spec) = token else { continue }
            if case .dynamic(let widthPos) = spec.width {
                _ = allocatePosition(explicit: widthPos, used: &used, cursor: &nextArg)
            }
            if case .dynamic(let precPos) = spec.precision {
                _ = allocatePosition(explicit: precPos, used: &used, cursor: &nextArg)
            }
            let valuePos = allocatePosition(explicit: spec.explicitPosition, used: &used, cursor: &nextArg)
            if case .standard(let length, let conversion) = spec.kind,
               numericConversions.contains(conversion) {
                return (position: valuePos, valueType: "\(length)\(conversion)")
            }
        }
        return nil
    }

    static func rewritePositional(
        _ format: String,
        substitutionArgNums: [String: Int]
    ) -> (format: String, substitutionPositions: [String: Int]) {
        let tokens = tokenize(format, allowArgPlaceholder: false)
        var used = collectUsedPositions(in: tokens, initial: Set(substitutionArgNums.values))
        var nextArg = 1
        var output = ""
        var substitutionPositions: [String: Int] = [:]

        for token in tokens {
            switch token {
            case .literal(let text):
                output += text
            case .specifier(let spec):
                let widthText = formatWidth(spec.width, used: &used, cursor: &nextArg)
                let precisionText = formatPrecision(spec.precision, used: &used, cursor: &nextArg)
                let position = resolveValuePosition(
                    spec,
                    substitutionArgNums: substitutionArgNums,
                    used: &used,
                    cursor: &nextArg
                )
                if case .substitution(let name) = spec.kind {
                    substitutionPositions[name] = position
                }
                output += renderSpecifier(
                    position: position,
                    flags: spec.flags,
                    width: widthText,
                    precision: precisionText,
                    kind: spec.kind
                )
            }
        }
        return (output, substitutionPositions)
    }

    static func rewriteSubstitutionBranch(
        _ branch: String,
        argNum: Int,
        formatSpecifier: String
    ) -> String {
        let tokens = tokenize(branch, allowArgPlaceholder: true)
        var used = collectUsedPositions(in: tokens, initial: [argNum])
        var nextArg = 1
        var output = ""

        for token in tokens {
            switch token {
            case .literal(let text):
                output += text
            case .specifier(let spec):
                if case .argPlaceholder = spec.kind {
                    output += "%\(argNum)$\(formatSpecifier)"
                    continue
                }
                let widthText = formatWidth(spec.width, used: &used, cursor: &nextArg)
                let precisionText = formatPrecision(spec.precision, used: &used, cursor: &nextArg)
                let position = resolveValuePosition(
                    spec,
                    substitutionArgNums: [:],
                    used: &used,
                    cursor: &nextArg
                )
                output += renderSpecifier(
                    position: position,
                    flags: spec.flags,
                    width: widthText,
                    precision: precisionText,
                    kind: spec.kind
                )
            }
        }
        return output
    }

    private static func collectUsedPositions(
        in tokens: [Token],
        initial: Set<Int> = []
    ) -> Set<Int> {
        var used = initial
        for token in tokens {
            guard case .specifier(let spec) = token else { continue }
            if case .dynamic(let widthPos) = spec.width, let widthPos {
                used.insert(widthPos)
            }
            if case .dynamic(let precPos) = spec.precision, let precPos {
                used.insert(precPos)
            }
            if let pos = spec.explicitPosition {
                used.insert(pos)
            }
        }
        return used
    }

    private static func allocatePosition(
        explicit: Int?,
        used: inout Set<Int>,
        cursor: inout Int
    ) -> Int {
        if let explicit {
            used.insert(explicit)
            return explicit
        }
        while used.contains(cursor) {
            cursor += 1
        }
        used.insert(cursor)
        let assigned = cursor
        cursor += 1
        return assigned
    }

    private static func formatWidth(
        _ width: Width?,
        used: inout Set<Int>,
        cursor: inout Int
    ) -> String {
        guard let width else { return "" }
        switch width {
        case .fixed(let digits):
            return digits
        case .dynamic(let explicit):
            return "*\(allocatePosition(explicit: explicit, used: &used, cursor: &cursor))$"
        }
    }

    private static func formatPrecision(
        _ precision: Precision?,
        used: inout Set<Int>,
        cursor: inout Int
    ) -> String {
        guard let precision else { return "" }
        switch precision {
        case .fixed(let digits):
            return ".\(digits)"
        case .dynamic(let explicit):
            return ".*\(allocatePosition(explicit: explicit, used: &used, cursor: &cursor))$"
        }
    }

    private static func resolveValuePosition(
        _ spec: ParsedSpecifier,
        substitutionArgNums: [String: Int],
        used: inout Set<Int>,
        cursor: inout Int
    ) -> Int {
        if let explicit = spec.explicitPosition {
            return explicit
        }
        if case .substitution(let name) = spec.kind, let argNum = substitutionArgNums[name] {
            used.insert(argNum)
            return argNum
        }
        return allocatePosition(explicit: nil, used: &used, cursor: &cursor)
    }

    private static func renderSpecifier(
        position: Int,
        flags: String,
        width: String,
        precision: String,
        kind: Kind
    ) -> String {
        switch kind {
        case .substitution(let name):
            "%\(position)$#@\(name)@"
        case .standard(let length, let conversion):
            "%\(position)$\(flags)\(width)\(precision)\(length)\(conversion)"
        case .argPlaceholder:
            "%arg"
        }
    }

    private static func tokenize(_ string: String, allowArgPlaceholder: Bool) -> [Token] {
        var tokens: [Token] = []
        var literalStart = string.startIndex
        var cursor = string.startIndex

        while cursor < string.endIndex {
            guard string[cursor] == "%" else {
                cursor = string.index(after: cursor)
                continue
            }
            let next = string.index(after: cursor)
            if next < string.endIndex, string[next] == "%" {
                cursor = string.index(after: next)
                continue
            }
            if let (spec, afterSpec) = parseSpecifier(
                in: string,
                from: next,
                allowArgPlaceholder: allowArgPlaceholder
            ) {
                if literalStart < cursor {
                    tokens.append(.literal(String(string[literalStart..<cursor])))
                }
                tokens.append(.specifier(spec))
                cursor = afterSpec
                literalStart = afterSpec
            } else {
                cursor = next
            }
        }
        if literalStart < string.endIndex {
            tokens.append(.literal(String(string[literalStart..<string.endIndex])))
        }
        return tokens
    }

    private static func parseSpecifier(
        in string: String,
        from start: String.Index,
        allowArgPlaceholder: Bool
    ) -> (ParsedSpecifier, String.Index)? {
        var idx = start
        if allowArgPlaceholder, string[idx...].hasPrefix("arg") {
            let afterArg = string.index(idx, offsetBy: 3)
            if afterArg == string.endIndex || !string[afterArg].isLetter {
                let spec = ParsedSpecifier(
                    explicitPosition: nil,
                    flags: "",
                    width: nil,
                    precision: nil,
                    kind: .argPlaceholder
                )
                return (spec, afterArg)
            }
        }

        let explicitPosition = parsePositionalIndex(in: string, from: &idx)
        if string[idx...].hasPrefix("#@") {
            let nameStart = string.index(idx, offsetBy: 2)
            if let nameEnd = string[nameStart...].firstIndex(of: "@"), nameEnd > nameStart {
                let name = String(string[nameStart..<nameEnd])
                let after = string.index(after: nameEnd)
                let spec = ParsedSpecifier(
                    explicitPosition: explicitPosition,
                    flags: "",
                    width: nil,
                    precision: nil,
                    kind: .substitution(name: name)
                )
                return (spec, after)
            }
        }

        let flags = parseFlags(in: string, from: &idx)
        let width = parseWidth(in: string, from: &idx)
        let precision = parsePrecision(in: string, from: &idx)
        let length = parseLength(in: string, from: &idx)

        guard idx < string.endIndex, conversionChars.contains(string[idx]) else {
            return nil
        }
        let conversion = string[idx]
        let after = string.index(after: idx)
        let spec = ParsedSpecifier(
            explicitPosition: explicitPosition,
            flags: flags,
            width: width,
            precision: precision,
            kind: .standard(length: length, conversion: conversion)
        )
        return (spec, after)
    }

    private static func parsePositionalIndex(in string: String, from idx: inout String.Index) -> Int? {
        var scan = idx
        while scan < string.endIndex, string[scan].isASCII, string[scan].isNumber {
            scan = string.index(after: scan)
        }
        guard scan > idx, scan < string.endIndex, string[scan] == "$",
              let value = Int(string[idx..<scan]), value > 0
        else { return nil }
        idx = string.index(after: scan)
        return value
    }

    private static func parseFlags(in string: String, from idx: inout String.Index) -> String {
        let start = idx
        while idx < string.endIndex, flagChars.contains(string[idx]) {
            idx = string.index(after: idx)
        }
        return String(string[start..<idx])
    }

    private static func parseWidth(in string: String, from idx: inout String.Index) -> Width? {
        guard idx < string.endIndex else { return nil }
        if string[idx] == "*" {
            idx = string.index(after: idx)
            let position = parsePositionalIndex(in: string, from: &idx)
            return .dynamic(position: position)
        }
        let start = idx
        while idx < string.endIndex, string[idx].isASCII, string[idx].isNumber {
            idx = string.index(after: idx)
        }
        return idx > start ? .fixed(String(string[start..<idx])) : nil
    }

    private static func parsePrecision(in string: String, from idx: inout String.Index) -> Precision? {
        guard idx < string.endIndex, string[idx] == "." else { return nil }
        idx = string.index(after: idx)
        if idx < string.endIndex, string[idx] == "*" {
            idx = string.index(after: idx)
            let position = parsePositionalIndex(in: string, from: &idx)
            return .dynamic(position: position)
        }
        let start = idx
        while idx < string.endIndex, string[idx].isASCII, string[idx].isNumber {
            idx = string.index(after: idx)
        }
        return .fixed(String(string[start..<idx]))
    }

    private static func parseLength(in string: String, from idx: inout String.Index) -> String {
        for prefix in lengthPrefixes where string[idx...].hasPrefix(prefix) {
            idx = string.index(idx, offsetBy: prefix.count)
            return prefix
        }
        return ""
    }
}
