/// A printf-style format string, as used by `String(format:)` and string catalogs.
struct FormatString: Equatable, Sendable {
    enum Token: Equatable, Sendable {
        case literal(String)
        case specifier(FormatSpecifier)
    }

    var tokens: [Token]

    init(_ string: String) {
        var parser = FormatStringParser(string)
        tokens = parser.parse()
    }

    var specifiers: [FormatSpecifier] {
        tokens.compactMap {
            if case .specifier(let specifier) = $0 { specifier } else { nil }
        }
    }

    /// The specifiers in the string, along with the argument each one consumes.
    ///
    /// Specifiers without an explicit position consume arguments in order.
    var positionedSpecifiers: [(position: Int, specifier: FormatSpecifier)] {
        var next = 1
        return specifiers.map { specifier in
            if let position = specifier.position {
                return (position, specifier)
            }
            defer { next += 1 }
            return (next, specifier)
        }
    }

    /// The string with every specifier given an explicit position.
    var withExplicitPositions: String {
        let positions = positionedSpecifiers.map(\.position)
        var index = 0
        return tokens.map { token in
            switch token {
            case .literal(let text):
                return text
            case .specifier(var specifier):
                specifier.position = positions[index]
                index += 1
                return specifier.description
            }
        }.joined()
    }

    var description: String {
        tokens.map {
            switch $0 {
            case .literal(let text): text
            case .specifier(let specifier): specifier.description
            }
        }.joined()
    }
}

struct FormatSpecifier: Equatable, Sendable, CustomStringConvertible {
    enum Kind: Equatable, Sendable {
        /// A conventional specifier such as `%lld` or `%-5.2f`.
        ///
        /// - Parameters:
        ///   - options: The flags, width and precision (e.g. `-5.2`).
        ///   - length: The length modifier (e.g. `ll`).
        ///   - conversion: The conversion character (e.g. `d`, `@`).
        case argument(options: String, length: String, conversion: Character)
        /// A reference to a named substitution in a string catalog, written as `%#@name@`.
        case substitution(name: String)
    }

    var position: Int?
    var kind: Kind

    /// The type of the argument, as it appears in `NSStringFormatValueTypeKey`: the
    /// length modifier and conversion (e.g. `lld`).
    var valueType: String? {
        guard case .argument(_, let length, let conversion) = kind else { return nil }
        return length + String(conversion)
    }

    /// Whether this specifier formats a number (as opposed to an object or string).
    var isNumeric: Bool {
        guard case .argument(_, _, let conversion) = kind else { return false }
        return !"@sSp".contains(conversion)
    }

    /// The specifier with its position removed.
    var positionless: FormatSpecifier {
        var copy = self
        copy.position = nil
        return copy
    }

    var description: String {
        let position = position.map { "\($0)$" } ?? ""
        switch kind {
        case .argument(let options, let length, let conversion):
            return "%\(position)\(options)\(length)\(conversion)"
        case .substitution(let name):
            return "%\(position)#@\(name)@"
        }
    }
}

private struct FormatStringParser {
    private static let flags: Set<Unicode.Scalar> = ["-", "+", " ", "#", "0"]
    private static let lengths = ["hh", "ll", "h", "l", "q", "L", "z", "t", "j"]
    private static let conversions: Set<Unicode.Scalar> = Set("@dDiuUxXoOfFeEgGaAcCsSp".unicodeScalars)

    private let scalars: [Unicode.Scalar]
    private var index = 0

    init(_ string: String) {
        scalars = Array(string.unicodeScalars)
    }

    mutating func parse() -> [FormatString.Token] {
        var tokens: [FormatString.Token] = []
        var literal = String.UnicodeScalarView()

        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "%" {
                if peek(1) == "%" {
                    literal.append(contentsOf: "%%".unicodeScalars)
                    index += 2
                    continue
                }
                let start = index
                if let specifier = parseSpecifier() {
                    if !literal.isEmpty {
                        tokens.append(.literal(String(literal)))
                        literal = String.UnicodeScalarView()
                    }
                    tokens.append(.specifier(specifier))
                    continue
                }
                index = start
            }
            literal.append(scalar)
            index += 1
        }

        if !literal.isEmpty {
            tokens.append(.literal(String(literal)))
        }
        return tokens
    }

    private func peek(_ offset: Int) -> Unicode.Scalar? {
        let target = index + offset
        return target < scalars.count ? scalars[target] : nil
    }

    private mutating func readDigits() -> String {
        var digits = ""
        while let scalar = peek(0), ("0"..."9").contains(scalar) {
            digits.unicodeScalars.append(scalar)
            index += 1
        }
        return digits
    }

    /// Parses the specifier at `index` (which points to a `%`), advancing past it on success.
    private mutating func parseSpecifier() -> FormatSpecifier? {
        index += 1

        var position: Int?
        let positionStart = index
        let digits = readDigits()
        if !digits.isEmpty, peek(0) == "$", let value = Int(digits), value > 0 {
            position = value
            index += 1
        } else {
            index = positionStart
        }

        if peek(0) == "#", peek(1) == "@" {
            let nameStart = index + 2
            if let end = scalars[nameStart...].firstIndex(of: "@"), end > nameStart {
                var name = String.UnicodeScalarView()
                name.append(contentsOf: scalars[nameStart..<end])
                index = end + 1
                return FormatSpecifier(position: position, kind: .substitution(name: String(name)))
            }
        }

        var options = String.UnicodeScalarView()
        while let scalar = peek(0), Self.flags.contains(scalar) {
            options.append(scalar)
            index += 1
        }
        // Like xcstringstool, we don't support `*` (a width or precision taken from an
        // argument), so `%*d` isn't treated as a specifier at all.
        options.append(contentsOf: readDigits().unicodeScalars)
        if peek(0) == "." {
            options.append(".")
            index += 1
            options.append(contentsOf: readDigits().unicodeScalars)
        }

        var length = ""
        for candidate in Self.lengths where candidate.unicodeScalars.elementsEqual(
            scalars[index...].prefix(candidate.unicodeScalars.count)
        ) {
            length = candidate
            index += candidate.unicodeScalars.count
            break
        }

        guard let conversion = peek(0), Self.conversions.contains(conversion) else { return nil }
        index += 1
        return FormatSpecifier(
            position: position,
            kind: .argument(options: String(options), length: length, conversion: Character(conversion))
        )
    }
}
