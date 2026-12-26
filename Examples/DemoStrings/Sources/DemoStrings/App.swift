import ExampleSupport
import Foundation
import SwiftUI

@main struct DemoApp: App {
    var body: some Scene {
        WindowGroup {
            Text("Hello, world!")
                .task {
                    checkStrings()
                    Example.pass()
                }
        }
    }
}

/// Looks up strings from the compiled Localizable.xcstrings, both by key and
/// through the symbols generated for manually-managed strings.
private func checkStrings() {
    let bundle = LocalizedStringResource.BundleDescription.atURL(#bundle.bundleURL)
    let count = 3

    // Strings extracted from code. The source language value comes from the code.
    expect(LocalizedStringResource("Hello", bundle: bundle), in: "en", toBe: "Hello")
    expect(LocalizedStringResource("Hello", bundle: bundle), in: "fr", toBe: "Bonjour")
    expect(LocalizedStringResource("\(count) items", bundle: bundle), in: "en", toBe: "3 items")
    expect(LocalizedStringResource("\(count) items", bundle: bundle), in: "fr", toBe: "3 éléments")

    // Generated symbols.
    expect(.farewell, in: "en", toBe: "Goodbye")
    expect(.farewell, in: "fr", toBe: "Au revoir")
    expect(.greeting("Ada"), in: "en", toBe: "Hello, Ada!")
    expect(.greeting("Ada"), in: "fr", toBe: "Bonjour, Ada !")
    expect(.itemCount(1), in: "en", toBe: "1 item")
    expect(.itemCount(count), in: "fr", toBe: "3 éléments")
    expect(.birdsInTrees(birds: 1, trees: count), in: "en", toBe: "1 bird in 3 trees")

    // Like Xcode, untranslated manual strings with arguments resolve to their key
    // rather than the symbol's default value (which only contains the arguments).
    expect(.greeting("Ada"), in: "de", toBe: "greeting")

    print("Strings look good")
}

private func expect(_ resource: LocalizedStringResource, in language: String, toBe expected: String) {
    var resource = resource
    resource.locale = Locale(identifier: language)
    let actual = String(localized: resource)
    guard actual == expected else {
        fatalError("\(resource.key) in \(language) is \"\(actual)\", expected \"\(expected)\"")
    }
}
