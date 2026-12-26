import Foundation

/// The subset of property list values that appear in `.strings` and `.stringsdict` files.
indirect enum StringsPropertyList: Equatable, Sendable {
    case string(String)
    case dictionary([String: StringsPropertyList])

    /// Serializes the value as an XML property list, formatted the same way as
    /// `PropertyListSerialization` on Darwin (and therefore Xcode's xcstringstool).
    ///
    /// We write this by hand so that the output is identical across platforms.
    func xmlData() -> Data {
        var output = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">

        """
        write(to: &output, depth: 0)
        output += "</plist>\n"
        return Data(output.utf8)
    }

    private func write(to output: inout String, depth: Int) {
        let indent = String(repeating: "\t", count: depth)
        switch self {
        case .string(let value):
            output += "\(indent)<string>\(Self.escape(value))</string>\n"
        case .dictionary(let entries) where entries.isEmpty:
            output += "\(indent)<dict/>\n"
        case .dictionary(let entries):
            output += "\(indent)<dict>\n"
            for key in entries.keys.sorted(by: Self.isOrderedBefore) {
                output += "\(indent)\t<key>\(Self.escape(key))</key>\n"
                entries[key]!.write(to: &output, depth: depth + 1)
            }
            output += "\(indent)</dict>\n"
        }
    }

    /// CoreFoundation sorts keys by comparing UTF-16 code units.
    private static func isOrderedBefore(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf16.lexicographicallyPrecedes(rhs.utf16)
    }

    private static func escape(_ string: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(string.utf8.count)
        for scalar in string.unicodeScalars {
            switch scalar {
            case "&": escaped += "&amp;"
            case "<": escaped += "&lt;"
            case ">": escaped += "&gt;"
            default: escaped.unicodeScalars.append(scalar)
            }
        }
        return escaped
    }
}
