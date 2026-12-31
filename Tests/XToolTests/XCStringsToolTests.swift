import Dependencies
import Foundation
import StringCatalogs
import Testing
import XCLIUtils
import XUtils

#if os(macOS)
import Subprocess
import System
#endif

struct XCStringsToolTests {
    private struct Run {
        var status: Int32
        var stdout: String
        var stderr: String
    }

    private func run(_ arguments: [String], in directory: URL) async throws -> Run {
        let result = try await withDependencies {
            $0.workingDirectory = directory
        } operation: {
            try await XCStringsTool().execute(commandLine: ["/usr/bin/xcstringstool"] + arguments)
        }
        guard case .result(.exit(let status), let stdout, let stderr) = result else {
            Issue.record("Unexpected result: \(result)")
            return Run(status: -1, stdout: "", stderr: "")
        }
        return Run(
            status: status,
            stdout: String(decoding: stdout, as: UTF8.self),
            stderr: String(decoding: stderr, as: UTF8.self),
        )
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("XCStringsToolTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func readPlist(_ url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        return try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    @Test func compilesOnlySourceStringsThatNeedIt() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = fixtureURL("XCStrings/Localizable.xcstrings")

        let result = try await run(["compile", "--output-directory", "out", input.path], in: root)
        #expect(result.status == 0, "\(result.stderr)")

        // Strings extracted from code only need a source-language value if one was
        // provided explicitly; manually-managed strings always need one.
        let english = try readPlist(root.appendingPathComponent("out/en.lproj/Localizable.strings"))
        #expect(english["Hello"] == nil)
        #expect(english["ewv"] == nil)
        #expect(english["different in en"] as? String == "Different!")
        #expect(english["manual_nolocal"] as? String == "manual_nolocal")
        #expect(english["migrated"] as? String == "Migrated value")

        let french = try readPlist(root.appendingPathComponent("out/fr.lproj/Localizable.strings"))
        #expect(french["Hello"] as? String == "Bonjour")
        #expect(french["stale_key"] as? String == "Périmé")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("out/de.lproj/Localizable.stringsdict").path))

        let forced = try await run(
            ["compile", "--force-build-all-strings", "-l", "en", "-o", "forced", input.path],
            in: root,
        )
        #expect(forced.status == 0, "\(forced.stderr)")
        let forcedEnglish = try readPlist(root.appendingPathComponent("forced/en.lproj/Localizable.strings"))
        #expect(forcedEnglish["Hello"] as? String == "Hello")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("forced/fr.lproj").path))
    }

    @Test func compilesAppShortcutPhrases() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = fixtureURL("XCStrings/AppShortcuts.xcstrings")
        let result = try await run(["compile", "-o", "out", input.path], in: root)
        try #require(result.status == 0, "\(result.stderr)")

        let french = try readPlist(root.appendingPathComponent("out/fr.lproj/AppShortcuts.strings"))
        #expect(french["#!SET#!_Open ${applicationName}[0]"] as? String == "Ouvrir ${applicationName}")
        #expect(french["#!SET#!_Open ${applicationName}[1]"] as? String == "Lancer ${applicationName}")
        let japanese = try readPlist(root.appendingPathComponent("out/ja.lproj/AppShortcuts.strings"))
        #expect(japanese["#!SET#!_Open ${applicationName}[0]"] as? String == "${applicationName}を開く")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("out/en.lproj/AppShortcuts.strings").path))
    }

    @Test func rejectsStringSetsThatConflictWithKeys() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = fixtureURL("XCStrings/StringSetConflicts.xcstrings")

        let result = try await run(["compile", "-o", "out", input.path], in: root)
        #expect(result.status == 1)
        #expect(result.stderr == """
        \(input.path): error: String key '#!SET#!_k[0]' conflicts with compiled set element for 'k' (fr: #!SET#!_k[0])

        """)
    }

    @Test(arguments: [
        (
            #"{"variations": {"device": {"iphone": {"stringSet": {"state": "translated", "values": ["i"]}}}}}"#,
            "Found a string set nested in a variation, at variationKey 'iphone'. Variations cannot contain string sets."
        ),
        (
            #"{"stringSet": {"values": ["a"]}}"#,
            "Missing required key 'state' inside 'strings' -> 'k' -> 'localizations' -> 'fr' -> 'stringSet'"
        ),
    ])
    func rejectsMalformedStringSets(localization: String, message: String) async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("Broken.xcstrings")
        try Data(#"{"sourceLanguage": "en", "strings": {"k": {"localizations": {"fr": \#(localization)}}}}"#.utf8)
            .write(to: input)

        // These are decoding errors, so even a dry run reports them.
        for mode in [["compile"], ["compile", "--dry-run"], ["generate-symbols", "-l", "swift"]] {
            let result = try await run(mode + ["-o", "out", input.path], in: root)
            #expect(result.status == 1)
            #expect(result.stderr == "\(input.path): error: \(message)\n")
        }
    }

    @Test func compilesVariations() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = fixtureURL("XCStrings/Variations.xcstrings")

        let result = try await run(["compile", "-o", "out", input.path], in: root)
        #expect(result.status == 0, "\(result.stderr)")

        let english = try readPlist(root.appendingPathComponent("out/en.lproj/Variations.stringsdict"))
        let plural = try #require(english["%lld items"] as? [String: Any])
        #expect(plural["NSStringLocalizedFormatKey"] as? String == "%#@value@")
        let value = try #require(plural["value"] as? [String: String])
        #expect(value == [
            "NSStringFormatSpecTypeKey": "NSStringPluralRuleType",
            "NSStringFormatValueTypeKey": "lld",
            "one": "%lld item",
            "other": "%lld items",
        ])

        let substitution = try #require(english["%lld birds in %lld trees"] as? [String: Any])
        #expect(substitution["NSStringLocalizedFormatKey"] as? String == "%1$#@birds@ in %2$#@trees@")
        #expect((substitution["trees"] as? [String: String])?["one"] == "%2$lld tree")

        // The device fallback goes into the .strings file.
        let device = try #require(english["device"] as? [String: Any])
        #expect(device["NSStringDeviceSpecificRuleType"] as? [String: String] == ["iphone": "Tap", "mac": "Click"])
        let strings = try readPlist(root.appendingPathComponent("out/en.lproj/Variations.strings"))
        #expect(strings["device"] as? String == "Press")

        // Plurals that need positional arguments get them.
        let french = try readPlist(root.appendingPathComponent("out/fr.lproj/Variations.stringsdict"))
        let mixed = try #require(french["%@ and %lld"] as? [String: Any])
        #expect(mixed["NSStringLocalizedFormatKey"] as? String == "%2$#@value@")
        #expect((mixed["value"] as? [String: String])?["one"] == "%1$@ et %2$lld chose")
    }

    @Test func dryRunListsOutputsWithoutValidating() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = fixtureURL("XCStrings/CompileErrors.xcstrings")

        // SwiftBuild inserts --dry-run right after the subcommand.
        let result = try await run(["compile", "--dry-run", "--output-directory", "out", input.path], in: root)
        #expect(result.status == 0, "\(result.stderr)")
        let out = root.appendingPathComponent("out").path
        #expect(result.stdout.split(separator: "\n") == [
            "\(out)/en.lproj/CompileErrors.strings",
            "\(out)/en.lproj/CompileErrors.stringsdict",
            "\(out)/fr.lproj/CompileErrors.strings",
            "\(out)/fr.lproj/CompileErrors.stringsdict",
        ])
        #expect(!FileManager.default.fileExists(atPath: out))
    }

    @Test func reportsCompileErrorsForSwiftBuild() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = fixtureURL("XCStrings/CompileErrors.xcstrings")

        let result = try await run(["compile", "--output-directory", "out", input.path], in: root)
        #expect(result.status == 1)
        let lines = result.stderr.split(separator: "\n").map(String.init)
        // The format that StringCatalogCompilerOutputParser parses.
        #expect(lines.contains("""
        \(input.path): error: Cannot infer format specifier for string group because more than one numerical \
        specifier was found (fr: %d %@ %f)
        """))
        #expect(lines.contains("""
        \(input.path): error: Fallback value cannot be further varied (en: devsub %lld|==|device.other)
        """))
        // `%*d` isn't a specifier, so it can't select the plural category.
        #expect(lines.contains("""
        \(input.path): error: Plural variation requires referencing the number in the string. To maintain \
        grammatical correctness for strings that do not reference the number of items, use separate top-level \
        strings for one and greater than one. (en: plural without number %*d)
        """))
        #expect(lines.count == 4)
    }

    @Test func reportsMalformedCatalogs() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("Broken.xcstrings")
        try Data(#"{"sourceLanguage": "en", "strings": {"k": {"localizations": {"fr": {"stringUnit": {}}}}}}"#.utf8)
            .write(to: input)

        let result = try await run(["compile", "--dry-run", "-o", "out", "Broken.xcstrings"], in: root)
        #expect(result.status == 1)
        // SwiftBuild extracts errors from a failed dry run with this pattern.
        let message = try #/^(?:[^:]+: )?error: (.*)$/#.anchorsMatchLineEndings().firstMatch(in: result.stderr)?.output.1
        #expect(message.map(String.init) == """
        Missing required key 'value' inside 'strings' -> 'k' -> 'localizations' -> 'fr' -> 'stringUnit'
        """)
    }

    @Test func rejectsArgumentNumbersBelowOne() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("Strings.xcstrings")
        let substitution = """
        "formatSpecifier": "lld", "variations": { "plural": { "other": { "stringUnit": { "state": "translated", "value": "%arg" } } } }
        """
        // Arguments 0 and 2 would pass a check that only compares the highest argument
        // number against the number of arguments.
        try Data("""
        {
          "sourceLanguage": "en",
          "strings": {
            "gap": {
              "extractionState": "manual",
              "localizations": { "en": {
                "stringUnit": { "state": "translated", "value": "%#@a@ %#@b@" },
                "substitutions": { "a": { "argNum": 0, \(substitution) }, "b": { "argNum": 2, \(substitution) } }
              } }
            }
          },
          "version": "1.0"
        }
        """.utf8).write(to: input)

        let result = try await run(["generate-symbols", "-l", "swift", "-o", "out", input.path], in: root)
        #expect(result.status == 1)
        #expect(result.stderr == """
        \(input.path): error: Some argument numbers were skipped. Make sure that each argument number is referenced \
        in the translation of at least one language. (allLocales: gap)

        """)
    }

    @Test func rejectsLanguagesThatEscapeTheOutputDirectory() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("Strings.xcstrings")
        try Data("""
        {
          "sourceLanguage": "en",
          "strings": {
            "k": { "localizations": {
              "en": { "stringUnit": { "state": "translated", "value": "en" } },
              "../evil": { "stringUnit": { "state": "translated", "value": "evil" } }
            } }
          },
          "version": "1.0"
        }
        """.utf8).write(to: input)

        let dryRun = try await run(["compile", "--dry-run", "-o", "out", input.path], in: root)
        #expect(dryRun.stdout == "\(root.path)/out/en.lproj/Strings.strings\n")

        let result = try await run(["compile", "-o", "out", input.path], in: root)
        #expect(result.status == 1)
        #expect(result.stderr == "\(input.path): error: Invalid language code '../evil'\n")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("evil.lproj").path))
    }

    @Test func generatesSymbols() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("Strings.xcstrings")
        try Data("""
        {
          "sourceLanguage": "en",
          "strings": {
            "extracted": {},
            "greeting": {
              "extractionState": "manual",
              "comment": "Shown on launch",
              "localizations": { "en": { "stringUnit": { "state": "translated", "value": "Hello, %@!" } } }
            },
            "item_count": {
              "extractionState": "manual",
              "localizations": { "en": { "variations": { "plural": {
                "one": { "stringUnit": { "state": "translated", "value": "%lld item" } },
                "other": { "stringUnit": { "state": "translated", "value": "%lld items" } }
              } } } }
            },
            "Title": { "extractionState": "manual" }
          },
          "version": "1.0"
        }
        """.utf8).write(to: input)

        let result = try await run(
            ["generate-symbols", "--language", "swift", "--output-directory", "Derived", input.path],
            in: root,
        )
        #expect(result.status == 0, "\(result.stderr)")
        let source = try String(
            contentsOf: root.appendingPathComponent("Derived/GeneratedStringSymbols_Strings.swift"),
            encoding: .utf8,
        )
        // swiftlint:disable line_length
        #expect(source.contains("""
            enum Strings {
                /**
                 Localized string for key “Title” in table “Strings.xcstrings”.
                 */
                static var title: LocalizedStringResource {
                    LocalizedStringResource("Title", table: "Strings", bundle: resourceBundleDescription)
                }

                /**
                 Shown on launch
                \u{20}
                 Localized string for key “greeting” in table “Strings.xcstrings”.
                 */
                static func greeting(_ arg1: String) -> LocalizedStringResource {
                    LocalizedStringResource("greeting", defaultValue: "\\(arg1)", table: "Strings", bundle: resourceBundleDescription)
                }

                /**
                 Localized string for key “item_count” in table “Strings.xcstrings”.
                 */
                static func itemCount(_ arg1: Int) -> LocalizedStringResource {
                    LocalizedStringResource("item_count", defaultValue: "\\(arg1, specifier: "%lld")", table: "Strings", bundle: resourceBundleDescription)
                }
            }
        """), "\(source)")
        // swiftlint:enable line_length
        #expect(!source.contains("extracted"))
    }

    @Test func generatesEmptyFileWithoutManualStrings() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = fixtureURL("XCStrings/no-manual-strings.xcstrings")

        let result = try await run(["generate-symbols", "-l", "swift", "-o", "out", input.path], in: root)
        #expect(result.status == 0, "\(result.stderr)")
        let output = root.appendingPathComponent("out/GeneratedStringSymbols_no-manual-strings.swift")
        #expect(try Data(contentsOf: output).isEmpty)
    }

    #if os(macOS)
    enum Mode: String, CaseIterable, CustomTestStringConvertible {
        case compile
        case compileDryRun
        case compileForced
        case compileLanguages
        case compileLanguagesDryRun
        case generateSymbols

        var arguments: [String] {
            switch self {
            case .compile: ["compile"]
            case .compileDryRun: ["compile", "--dry-run"]
            case .compileForced: ["compile", "--force-build-all-strings"]
            case .compileLanguages: ["compile", "-l", "fr", "-l", "ja"]
            case .compileLanguagesDryRun: ["compile", "--dry-run", "-l", "fr", "-l", "ja"]
            case .generateSymbols: ["generate-symbols", "--language", "swift"]
            }
        }

        var testDescription: String { rawValue }
    }

    static let fixtures = [
        "Localizable", "Variations", "CompileErrors", "ManualFallbacks", "Symbols", "symbol-names",
        "no-manual-strings", "EdgeCases", "AppShortcuts",
        "StringSets", "StringSetConflicts",
    ]

    /// Checks that we produce the same output as Xcode's xcstringstool.
    @Test(.requiresXcode, arguments: fixtures, Mode.allCases)
    func matchesXcode(fixture: String, mode: Mode) async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = fixtureURL("XCStrings/\(fixture).xcstrings").path
        let arguments = mode.arguments + ["--output-directory", "out", input]

        let xcodeDirectory = root.appendingPathComponent("xcode")
        let xtoolDirectory = root.appendingPathComponent("xtool")
        for directory in [xcodeDirectory, xtoolDirectory] {
            // xcstringstool doesn't create the output directory for generate-symbols.
            try FileManager.default.createDirectory(
                at: directory.appendingPathComponent("out"),
                withIntermediateDirectories: true,
            )
        }

        let tool = TestXcode.current().appendingPathComponent("Contents/Developer/usr/bin/xcstringstool")
        let xcodeRun = try await Subprocess.run(
            .path(FilePath(tool.path)),
            arguments: Arguments(arguments),
            workingDirectory: FilePath(xcodeDirectory.path),
            output: .string(limit: .max),
            error: .string(limit: .max),
        )
        let xcode = Run(
            status: xcodeRun.terminationStatus.isSuccess ? 0 : 1,
            stdout: xcodeRun.standardOutput,
            stderr: xcodeRun.standardError,
        )
        var xtool = try await run(arguments, in: xtoolDirectory)

        // Normalize paths printed by --dry-run. xcstringstool resolves /var to /private/var.
        func normalize(_ output: String, _ directory: URL) -> [String] {
            output
                .replacingOccurrences(of: "/private\(directory.path)", with: "<dir>")
                .replacingOccurrences(of: directory.path, with: "<dir>")
                .split(separator: "\n")
                .map(String.init)
                .sorted()
        }
        xtool.status = xtool.status == 0 ? 0 : 1
        #expect(xtool.status == xcode.status)
        #expect(normalize(xtool.stdout, xtoolDirectory) == normalize(xcode.stdout, xcodeDirectory))
        // xcstringstool reports errors in a nondeterministic order. Before Xcode 27.3, it also
        // stops after the first language that fails to compile (in a nondeterministic order),
        // whereas we report errors for every language, so only compare errors for the
        // languages that xcstringstool reported.
        let xcodeErrors = normalize(xcode.stderr, xcodeDirectory)
        var xtoolErrors = normalize(xtool.stderr, xtoolDirectory)
        if xcode.status != 0 {
            let languages = Set(xcodeErrors.map(diagnosticLanguage))
            xtoolErrors.removeAll { !languages.contains(diagnosticLanguage($0)) }
        }
        #expect(xtoolErrors == xcodeErrors)

        // xcstringstool writes partial output when compilation fails; we don't.
        guard xcode.status == 0 || mode == .generateSymbols else { return }
        let xcodeFiles = try files(in: xcodeDirectory.appendingPathComponent("out"))
        let xtoolFiles = try files(in: xtoolDirectory.appendingPathComponent("out"))
        #expect(xtoolFiles.keys.sorted() == xcodeFiles.keys.sorted())
        for (path, expected) in xcodeFiles {
            let actual = xtoolFiles[path]
            #expect(
                actual == expected,
                "\(path) differs:\n\(String(decoding: actual ?? Data(), as: UTF8.self))",
            )
        }
    }

    /// The language in a diagnostic like `<path>: error: <message> (fr: <key>)`.
    private func diagnosticLanguage(_ line: String) -> Substring? {
        guard line.hasSuffix(")"), let open = line.range(of: " (", options: .backwards) else { return nil }
        return line[open.upperBound...].prefix { $0 != ":" }
    }

    private func files(in directory: URL) throws -> [String: Data] {
        var files: [String: Data] = [:]
        let base = directory.resolvingSymlinksInPath().path + "/"
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else {
            return files
        }
        for case let url as URL in enumerator where !url.hasDirectoryPath {
            let path = url.resolvingSymlinksInPath().path.replacingOccurrences(of: base, with: "")
            files[path] = try Data(contentsOf: url)
        }
        return files
    }
    #endif
}
