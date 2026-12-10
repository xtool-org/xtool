import Foundation
import Testing
@testable import XToolSupport

struct XCStringsToolTests {
    @Test func compilesPlainStringsAndValidatesXMLPropertyList() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try writeCatalog(
            named: "Localizable.xcstrings",
            in: dir,
            json: [
                "sourceLanguage": "en",
                "version": "1.0",
                "strings": [
                    "greeting": [
                        "localizations": [
                            "en": ["stringUnit": ["state": "translated", "value": "Hello"]],
                            "fr": ["stringUnit": ["state": "translated", "value": "Bonjour"]],
                        ],
                    ],
                ],
            ]
        )
        let outputDir = dir.appending(path: "out", directoryHint: .isDirectory)

        let result = try await runTool([
            "xcstringstool", "compile",
            "--format", "stringsAndStringsdict",
            "--serialization-format", "text",
            "--output-directory", "out",
            "Localizable.xcstrings",
        ], workingDirectory: dir.path)

        #expect(result.exitCode == 0)
        #expect(result.stdout.isEmpty)
        #expect(result.stderr.isEmpty)

        let enStrings = try readPlist(
            at: outputDir.appending(path: "en.lproj/Localizable.strings")
        ) as? [String: String]
        let frStrings = try readPlist(
            at: outputDir.appending(path: "fr.lproj/Localizable.strings")
        ) as? [String: String]
        #expect(enStrings == ["greeting": "Hello"])
        #expect(frStrings == ["greeting": "Bonjour"])
    }

    @Test func emptyCatalogProducesNoOutputsAndInvalidJSONFails() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let emptyInput = try writeCatalog(
            named: "Empty.xcstrings",
            in: dir,
            json: ["sourceLanguage": "en", "version": "1.0", "strings": [:]]
        )
        let outputDir = dir.appending(path: "out", directoryHint: .isDirectory)

        let emptyDryRun = try await runTool([
            "xcstringstool", "compile", "--dry-run",
            "--output-directory", outputDir.path,
            emptyInput.path,
        ])
        #expect(emptyDryRun.exitCode == 0)
        #expect(emptyDryRun.stdout.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: outputDir.path))

        let badInput = dir.appending(path: "Broken.xcstrings")
        try Data("{not valid json".utf8).write(to: badInput)
        let badResult = try await runTool([
            "xcstringstool", "compile",
            "--output-directory", outputDir.path,
            badInput.path,
        ])
        #expect(badResult.exitCode == 1)
        #expect(badResult.stderr.contains("\(badInput.path): error:"))
    }

    @Test func filtersRequestedLanguagesAndRespectsShouldTranslate() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let input = try writeCatalog(
            named: "Localizable.xcstrings",
            in: dir,
            json: [
                "sourceLanguage": "en",
                "version": "1.0",
                "strings": [
                    "app_title": [
                        "shouldTranslate": false,
                        "localizations": [
                            "en": ["stringUnit": ["state": "translated", "value": "Sample App"]],
                            "es": ["stringUnit": ["state": "translated", "value": "Ignored"]],
                            "fr": ["stringUnit": ["state": "translated", "value": "Ignored"]],
                        ],
                    ],
                    "welcome": [
                        "localizations": [
                            "en": ["stringUnit": ["state": "translated", "value": "Welcome"]],
                            "es": ["stringUnit": ["state": "translated", "value": "Bienvenido"]],
                            "fr": ["stringUnit": ["state": "translated", "value": "Bienvenue"]],
                        ],
                    ],
                ],
            ]
        )

        let enFrDir = dir.appending(path: "out-filtered", directoryHint: .isDirectory)
        let filtered = try await runTool([
            "xcstringstool", "compile",
            "-l", "en", "-l", "fr",
            "--output-directory", enFrDir.path,
            input.path,
        ])
        #expect(filtered.exitCode == 0)

        let enStrings = try readPlist(
            at: enFrDir.appending(path: "en.lproj/Localizable.strings")
        ) as? [String: String]
        let frStrings = try readPlist(
            at: enFrDir.appending(path: "fr.lproj/Localizable.strings")
        ) as? [String: String]
        #expect(enStrings == ["app_title": "Sample App", "welcome": "Welcome"])
        #expect(frStrings == ["welcome": "Bienvenue"])
        #expect(!FileManager.default.fileExists(
            atPath: enFrDir.appending(path: "es.lproj/Localizable.strings").path
        ))
    }

    @Test func handlesNewStateAndForceBuildAllStringsAndSourceFallback() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let input = try writeCatalog(
            named: "Localizable.xcstrings",
            in: dir,
            json: [
                "sourceLanguage": "en",
                "version": "1.0",
                "strings": [
                    "Fallback Key": [
                        "localizations": [
                            "fr": ["stringUnit": ["state": "new", "value": "Cle"]],
                        ],
                    ],
                    "done": [
                        "localizations": [
                            "en": ["stringUnit": ["state": "new", "value": "Done"]],
                            "fr": ["stringUnit": ["state": "translated", "value": "Fini"]],
                        ],
                    ],
                ],
            ]
        )

        let normalOut = dir.appending(path: "out-normal", directoryHint: .isDirectory)
        let normalResult = try await runTool([
            "xcstringstool", "compile",
            "--output-directory", normalOut.path,
            input.path,
        ])
        #expect(normalResult.exitCode == 0)

        let enStrings = try readPlist(
            at: normalOut.appending(path: "en.lproj/Localizable.strings")
        ) as? [String: String]
        let frNormal = try readPlist(
            at: normalOut.appending(path: "fr.lproj/Localizable.strings")
        ) as? [String: String]
        #expect(enStrings == ["Fallback Key": "Fallback Key", "done": "Done"])
        #expect(frNormal == ["done": "Fini"])

        let forcedOut = dir.appending(path: "out-forced", directoryHint: .isDirectory)
        let forcedResult = try await runTool([
            "xcstringstool", "compile", "--force-build-all-strings",
            "--output-directory", forcedOut.path,
            input.path,
        ])
        #expect(forcedResult.exitCode == 0)

        let frForced = try readPlist(
            at: forcedOut.appending(path: "fr.lproj/Localizable.strings")
        ) as? [String: String]
        #expect(frForced == ["Fallback Key": "Cle", "done": "Fini"])
    }

    @Test func compilesPluralsSubstitutionsAndDeviceVariations() throws {
        let catalog = try decodeCatalog(pluralsAndDeviceCatalog)

        let compiled = try StringCatalogCompiler.compile(catalog, tableName: "Localizable")
        let stringsData = try #require(
            compiled.outputs.first { $0.relativePath == "en.lproj/Localizable.strings" }?.data
        )
        let dictData = try #require(
            compiled.outputs.first { $0.relativePath == "en.lproj/Localizable.stringsdict" }?.data
        )

        let strings = try decodePlist(stringsData) as? [String: String]
        #expect(strings == ["tap_hint": "Select"])

        let dict = try #require(try decodePlist(dictData) as? [String: [String: Any]])
        let pluralRule = try #require(dict["%lld items"]?["value"] as? [String: String])
        #expect(dict["%lld items"]?["NSStringLocalizedFormatKey"] as? String == "%#@value@")
        #expect(pluralRule["NSStringFormatSpecTypeKey"] == "NSStringPluralRuleType")
        #expect(pluralRule["NSStringFormatValueTypeKey"] == "lld")
        #expect(pluralRule["one"] == "%1$lld item")
        #expect(pluralRule["other"] == "%1$lld items")

        let subEntry = try #require(dict["user_items_%@_%lld"])
        #expect(subEntry["NSStringLocalizedFormatKey"] as? String == "%2$#@items@ for %1$@")
        let itemsRule = try #require(subEntry["items"] as? [String: String])
        #expect(itemsRule["NSStringFormatValueTypeKey"] == "lld")
        #expect(itemsRule["one"] == "%2$lld item")
        #expect(itemsRule["other"] == "%2$lld items")

        let deviceRule = try #require(
            dict["tap_hint"]?["NSStringDeviceSpecificRuleType"] as? [String: String]
        )
        #expect(deviceRule == ["iphone": "Tap here", "mac": "Click here"])
    }

    @Test func filtersUnusedDeviceVariantSubstitutionsBeforeValidation() throws {
        let catalog = try decodeCatalog(unusedDeviceSubstitutionCatalog)

        let compiled = try StringCatalogCompiler.compile(catalog, tableName: "Localizable")
        #expect(compiled.warnings.contains { $0.contains("compiling 'iphone' variant only") })
        let dictData = try #require(
            compiled.outputs.first { $0.relativePath == "en.lproj/Localizable.stringsdict" }?.data
        )
        let dict = try #require(try decodePlist(dictData) as? [String: [String: Any]])
        let entry = try #require(dict["%lld files"])
        #expect(entry["NSStringLocalizedFormatKey"] as? String == "Tap %1$#@files_iphone@")
        #expect(entry["unused_broken"] == nil)
    }

    @Test func infersPluralCountSpecifierWhenBranchesOmitNumericPlaceholder() throws {
        let catalog = try decodeCatalog([
            "sourceLanguage": "en",
            "version": "1.0",
            "strings": [
                "%@ has %lld items in %lld boxes": [
                    "localizations": [
                        "en": [
                            "variations": [
                                "plural": [
                                    "one": ["stringUnit": [
                                        "state": "translated",
                                        "value": "%1$@ has one item in %3$lld boxes",
                                    ]],
                                    "other": ["stringUnit": [
                                        "state": "translated",
                                        "value": "%1$@ has many items in %3$lld boxes",
                                    ]],
                                ],
                            ],
                        ],
                    ],
                ],
            ],
        ])

        let compiled = try StringCatalogCompiler.compile(catalog, tableName: "Localizable")
        let dictData = try #require(
            compiled.outputs.first { $0.relativePath == "en.lproj/Localizable.stringsdict" }?.data
        )
        let dict = try #require(try decodePlist(dictData) as? [String: [String: Any]])
        let entry = try #require(dict["%@ has %lld items in %lld boxes"])
        #expect(entry["NSStringLocalizedFormatKey"] as? String == "%2$#@value@")
        let rule = try #require(entry["value"] as? [String: String])
        #expect(rule["NSStringFormatValueTypeKey"] == "lld")
        #expect(rule["other"] == "%1$@ has many items in %3$lld boxes")
    }

    @Test func tracksDynamicWidthAndPrecisionStarSpecifiersInOrder() {
        let implicit = FormatSpecifier.rewritePositional(
            "%*d and %#@items@",
            substitutionArgNums: [:]
        )
        #expect(implicit.format == "%2$*1$d and %3$#@items@")
        #expect(implicit.substitutionPositions == ["items": 3])

        let widthAndPrecision = FormatSpecifier.rewritePositional(
            "%*.*f %#@items@",
            substitutionArgNums: [:]
        )
        #expect(widthAndPrecision.format == "%3$*1$.*2$f %4$#@items@")
        #expect(widthAndPrecision.substitutionPositions == ["items": 4])

        let explicitStar = FormatSpecifier.rewritePositional(
            "%2$*1$d %#@items@",
            substitutionArgNums: [:]
        )
        #expect(explicitStar.format == "%2$*1$d %3$#@items@")
        #expect(explicitStar.substitutionPositions == ["items": 3])

        let reservedSub = FormatSpecifier.rewritePositional(
            "For %@, %#@items@",
            substitutionArgNums: ["items": 1]
        )
        #expect(reservedSub.format == "For %2$@, %1$#@items@")
        #expect(reservedSub.substitutionPositions == ["items": 1])
    }

    @Test func rejectsPathEscapesInBothDryRunAndCompileBeforeCreatingFiles() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let outputDir = dir.appending(path: "out", directoryHint: .isDirectory)
        let badSourceInput = try writeCatalog(
            named: "BadSource.xcstrings",
            in: dir,
            json: [
                "sourceLanguage": "../en",
                "version": "1.0",
                "strings": ["hello": [:]],
            ]
        )

        for dryRun in [true, false] {
            var args = ["xcstringstool", "compile"]
            if dryRun { args.append("--dry-run") }
            args.append(contentsOf: ["--output-directory", outputDir.path, badSourceInput.path])

            let sourceEscape = try await runTool(args)
            #expect(sourceEscape.exitCode == 1)
            #expect(sourceEscape.stdout.isEmpty)
            #expect(sourceEscape.stderr.contains("error:"))
            #expect(!FileManager.default.fileExists(atPath: outputDir.path))
        }

        let validInput = try writeCatalog(
            named: "Valid.xcstrings",
            in: dir,
            json: [
                "sourceLanguage": "en",
                "version": "1.0",
                "strings": ["hello": [:]],
            ]
        )
        for dryRun in [true, false] {
            var args = ["xcstringstool", "compile"]
            if dryRun { args.append("--dry-run") }
            args.append(contentsOf: ["-l", "../es", "--output-directory", outputDir.path, validInput.path])

            let langEscape = try await runTool(args)
            #expect(langEscape.exitCode == 1)
            #expect(langEscape.stdout.isEmpty)
            #expect(langEscape.stderr.contains("error:"))
            #expect(!FileManager.default.fileExists(atPath: outputDir.path))
        }

        #expect(throws: (any Error).self) {
            try XCStringsTool.resolveContainedOutputURL(
                relativePath: "../escape/Localizable.strings",
                inside: outputDir
            )
        }
        #expect(throws: (any Error).self) {
            try XCStringsTool.resolveContainedOutputURL(
                relativePath: "/tmp/other/Localizable.strings",
                inside: outputDir
            )
        }
    }

    @Test func dryRunPathsMatchCompiledFilesOnDisk() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let input = try writeCatalog(
            named: "Strings.xcstrings",
            in: dir,
            json: [
                "sourceLanguage": "en",
                "version": "1.0",
                "strings": [
                    "plain": [
                        "localizations": [
                            "en": ["stringUnit": ["state": "translated", "value": "Plain"]],
                            "es": ["stringUnit": ["state": "translated", "value": "Simple"]],
                        ],
                    ],
                    "%lld items": [
                        "localizations": [
                            "en": [
                                "variations": [
                                    "plural": [
                                        "one": ["stringUnit": ["state": "translated", "value": "%lld item"]],
                                        "other": ["stringUnit": ["state": "translated", "value": "%lld items"]],
                                    ],
                                ],
                            ],
                        ],
                    ],
                ],
            ]
        )
        let outputDir = dir.appending(path: "out", directoryHint: .isDirectory)

        let dryRun = try await runTool([
            "xcstringstool", "compile", "--dry-run",
            "--output-directory", outputDir.path,
            input.path,
        ])
        #expect(dryRun.exitCode == 0)
        #expect(!FileManager.default.fileExists(atPath: outputDir.path))

        let dryPaths = dryRun.stdout
            .split(separator: "\n")
            .map(String.init)
            .sorted()

        let realCompile = try await runTool([
            "xcstringstool", "compile",
            "--output-directory", outputDir.path,
            input.path,
        ])
        #expect(realCompile.exitCode == 0)
        #expect(realCompile.stdout.isEmpty)

        let expected = [
            outputDir.appending(path: "en.lproj/Strings.strings").path,
            outputDir.appending(path: "en.lproj/Strings.stringsdict").path,
            outputDir.appending(path: "es.lproj/Strings.strings").path,
        ].sorted()
        #expect(dryPaths == expected)
        for path in dryPaths {
            #expect(FileManager.default.fileExists(atPath: path))
        }
    }

    @Test func generateSymbolsWritesStubAndWarnsOnlyOnManualExtractionState() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let automaticInput = try writeCatalog(
            named: "AutoTable.xcstrings",
            in: dir,
            json: [
                "sourceLanguage": "en",
                "version": "1.0",
                "strings": [
                    "auto_key": ["extractionState": "stale"],
                ],
            ]
        )
        let autoOut = dir.appending(path: "derived-auto", directoryHint: .isDirectory)
        let autoResult = try await runTool([
            "xcstringstool", "generate-symbols",
            "--language", "swift",
            "--output-directory", autoOut.path,
            automaticInput.path,
        ])
        #expect(autoResult.exitCode == 0)
        #expect(autoResult.stderr.isEmpty)
        let autoStubPath = autoOut.appending(path: "GeneratedStringSymbols_AutoTable.swift")
        #expect(FileManager.default.fileExists(atPath: autoStubPath.path))

        let manualInput = try writeCatalog(
            named: "ManualTable.xcstrings",
            in: dir,
            json: [
                "sourceLanguage": "en",
                "version": "1.0",
                "strings": [
                    "manual_key": ["extractionState": "manual"],
                ],
            ]
        )
        let manualOut = dir.appending(path: "derived-manual", directoryHint: .isDirectory)
        let manualResult = try await runTool([
            "xcstringstool", "generate-symbols",
            "--language", "swift",
            "--output-directory", manualOut.path,
            manualInput.path,
        ])
        #expect(manualResult.exitCode == 0)
        #expect(manualResult.stderr.contains("\(manualInput.path): warning:"))
        #expect(manualResult.stderr.contains("manual"))
        let manualStubPath = manualOut.appending(path: "GeneratedStringSymbols_ManualTable.swift")
        let manualStub = try String(contentsOf: manualStubPath, encoding: .utf8)
        #expect(manualStub.contains("generate-symbols stub"))

        let escapeOut = dir.appending(path: "derived-escape", directoryHint: .isDirectory)
        let unsupportedLang = try await runTool([
            "xcstringstool", "generate-symbols",
            "--language", "objc",
            "--output-directory", escapeOut.path,
            manualInput.path,
        ])
        #expect(unsupportedLang.exitCode == 1)
        #expect(unsupportedLang.stderr.contains("error:"))
        #expect(!FileManager.default.fileExists(atPath: escapeOut.path))
        #expect(throws: (any Error).self) {
            try XCStringsTool.resolveContainedOutputURL(
                relativePath: "../GeneratedStringSymbols_ManualTable.swift",
                inside: escapeOut
            )
        }
    }
}

private extension XCStringsToolTests {
    var pluralsAndDeviceCatalog: [String: Any] {
        [
            "sourceLanguage": "en",
            "version": "1.0",
            "strings": [
                "%lld items": [
                    "localizations": [
                        "en": [
                            "variations": [
                                "plural": [
                                    "one": ["stringUnit": ["state": "translated", "value": "%lld item"]],
                                    "other": ["stringUnit": ["state": "translated", "value": "%lld items"]],
                                ],
                            ],
                        ],
                    ],
                ],
                "user_items_%@_%lld": [
                    "localizations": [
                        "en": [
                            "stringUnit": ["state": "translated", "value": "%#@items@ for %@"],
                            "substitutions": [
                                "items": [
                                    "argNum": 2,
                                    "formatSpecifier": "lld",
                                    "variations": [
                                        "plural": [
                                            "one": ["stringUnit": ["state": "translated", "value": "%arg item"]],
                                            "other": ["stringUnit": ["state": "translated", "value": "%arg items"]],
                                        ],
                                    ],
                                ],
                            ],
                        ],
                    ],
                ],
                "tap_hint": [
                    "localizations": [
                        "en": [
                            "variations": [
                                "device": [
                                    "iphone": ["stringUnit": ["state": "translated", "value": "Tap here"]],
                                    "mac": ["stringUnit": ["state": "translated", "value": "Click here"]],
                                    "other": ["stringUnit": ["state": "translated", "value": "Select"]],
                                ],
                            ],
                        ],
                    ],
                ],
            ],
        ]
    }

    var unusedDeviceSubstitutionCatalog: [String: Any] {
        [
            "sourceLanguage": "en",
            "version": "1.0",
            "strings": [
                "%lld files": [
                    "localizations": [
                        "en": [
                            "substitutions": [
                                "unused_broken": [
                                    "formatSpecifier": "lld",
                                    "variations": [
                                        "plural": [
                                            "one": ["stringUnit": ["state": "translated", "value": "%arg"]],
                                        ],
                                    ],
                                ],
                            ],
                            "variations": [
                                "device": [
                                    "iphone": [
                                        "stringUnit": ["state": "translated", "value": "Tap %#@files_iphone@"],
                                        "substitutions": [
                                            "files_iphone": [
                                                "argNum": 1,
                                                "formatSpecifier": "lld",
                                                "variations": [
                                                    "plural": [
                                                        "one": [
                                                            "stringUnit": [
                                                                "state": "translated",
                                                                "value": "%arg file",
                                                            ],
                                                        ],
                                                        "other": [
                                                            "stringUnit": [
                                                                "state": "translated",
                                                                "value": "%arg files",
                                                            ],
                                                        ],
                                                    ],
                                                ],
                                            ],
                                        ],
                                    ],
                                    "mac": [
                                        "stringUnit": ["state": "translated", "value": "Click %#@unused_broken@"],
                                    ],
                                ],
                            ],
                        ],
                    ],
                ],
            ],
        ]
    }

    func runTool(
        _ commandLine: [String],
        workingDirectory: String? = nil
    ) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
        let tool = XCStringsTool()
        let result = try await tool.execute(
            commandLine: commandLine,
            workingDirectory: workingDirectory,
            environment: [:]
        )
        switch result {
        case .deferred:
            Issue.record("Expected xcstringstool to execute synchronously without deferring")
            return (-1, "", "")
        case .result(let status, let stdout, let stderr):
            let code: Int32 = switch status {
            case .exit(let value): value
            case .uncaughtSignal(let signal): -signal
            }
            return (
                code,
                String(decoding: stdout, as: UTF8.self),
                String(decoding: stderr, as: UTF8.self)
            )
        }
    }

    func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "xcstringstool-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func writeCatalog(
        named name: String,
        in directory: URL,
        json: [String: Any]
    ) throws -> URL {
        let url = directory.appending(path: name)
        let data = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        try data.write(to: url)
        return url
    }

    func decodeCatalog(_ json: [String: Any]) throws -> StringCatalog {
        let data = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        return try StringCatalogCompiler.decode(data)
    }

    func readPlist(at url: URL) throws -> Any {
        let data = try Data(contentsOf: url)
        return try decodePlist(data)
    }

    func decodePlist(_ data: Data) throws -> Any {
        var format = PropertyListSerialization.PropertyListFormat.openStep
        let plist = try PropertyListSerialization.propertyList(from: data, format: &format)
        #expect(format == .xml)
        return plist
    }
}
