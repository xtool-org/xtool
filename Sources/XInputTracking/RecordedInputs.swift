import Crypto
import Foundation

/// The parts of the file system that something (e.g. a project's PIF) was derived from.
///
/// If ``firstChange()`` returns `nil`, re-deriving it would produce the same result.
public struct RecordedInputs: Sendable, Equatable {
    public enum PathKind: Sendable, Hashable {
        case missing
        case file
        case directory

        public init(path: String) {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) {
                self = isDirectory.boolValue ? .directory : .file
            } else {
                self = .missing
            }
        }
    }

    public struct Listing: Sendable, Hashable {
        public var path: String
        public var filter: any ListingFilter

        public init(path: String, filter: any ListingFilter) {
            self.path = path
            self.filter = filter
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.path == rhs.path && AnyHashable(lhs.filter) == AnyHashable(rhs.filter)
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(path)
            hasher.combine(AnyHashable(filter))
        }

        /// The relevant entries of the directory, sorted, or `nil` if it can't be listed.
        ///
        /// Names of subdirectories end with a slash, so that replacing a file with a directory is a change.
        public func entries() -> [String]? {
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: path) else { return nil }
            return normalize(entries)
        }

        func normalize(_ names: [String]) -> [String] {
            names.filter { filter.includes($0) }.sorted().map { name in
                PathKind(path: "\(path)/\(name)") == .directory ? "\(name)/" : name
            }
        }
    }

    /// Directories, and the relevant entries they had.
    public var listings: [Listing: [String]?] = [:]
    /// Paths whose existence (and kind) was checked.
    public var probes: [String: PathKind] = [:]
    /// Files whose contents were read, and a digest of those contents (`nil` if they couldn't be read).
    public var contents: [String: Data?] = [:]

    public init() {}

    public var isEmpty: Bool {
        listings.isEmpty && probes.isEmpty && contents.isEmpty
    }

    /// Describes the first input that no longer matches the file system, or returns `nil` if none have changed.
    public func firstChange() -> String? {
        for (path, digest) in contents where Self.digest(path: path) != digest {
            return "contents of \(path)"
        }
        for (listing, entries) in listings where listing.entries() != entries {
            return "entries of \(listing.path)"
        }
        for (path, kind) in probes where PathKind(path: path) != kind {
            return "existence of \(path)"
        }
        return nil
    }

    public enum ChangeKind: Sendable {
        case created
        case changed
        case deleted
    }

    /// Whether a change to `path` could make the inputs stale.
    ///
    /// This is cheaper than ``firstChange()``, but less precise: e.g. it doesn't check whether
    /// a changed file's contents actually differ.
    public func isAffected(by path: String, kind: ChangeKind) -> Bool {
        let url = URL(filePath: path).standardizedFileURL
        if contents[url.path] != nil { return true }
        switch kind {
        case .changed:
            return false
        case .created, .deleted:
            if probes[url.path] != nil { return true }
            let parent = url.deletingLastPathComponent().path
            let name = url.lastPathComponent
            if listings.keys.contains(where: { listing in
                listing.path == url.path || (listing.path == parent && listing.filter.includes(name))
            }) { return true }
            // moving or deleting a directory might only be reported for the directory itself
            let descendants = url.path + "/"
            return contents.keys.contains { $0.hasPrefix(descendants) }
                || probes.keys.contains { $0.hasPrefix(descendants) }
                || listings.keys.contains { $0.path.hasPrefix(descendants) }
        }
    }

    /// Adds the inputs from `other`, preferring its observations where both have one.
    public mutating func merge(_ other: RecordedInputs) {
        listings.merge(other.listings) { _, new in new }
        probes.merge(other.probes) { _, new in new }
        contents.merge(other.contents) { _, new in new }
    }

    /// Removes inputs whose paths don't satisfy `isIncluded`.
    public func filter(_ isIncluded: (String) -> Bool) -> RecordedInputs {
        var result = RecordedInputs()
        result.listings = listings.filter { isIncluded($0.key.path) }
        result.probes = probes.filter { isIncluded($0.key) }
        result.contents = contents.filter { isIncluded($0.key) }
        return result
    }

    /// Drops probes that are redundant with a listing of their parent directory.
    ///
    /// A listing already captures whether an entry exists and is a directory, so probing it again is wasted work.
    public mutating func removeRedundantProbes() {
        var listed: [String: [any ListingFilter]] = [:]
        for listing in listings.keys {
            listed[listing.path, default: []].append(listing.filter)
        }
        probes = probes.filter { path, _ in
            let url = URL(filePath: path)
            let name = url.lastPathComponent
            guard let filters = listed[url.deletingLastPathComponent().path] else { return true }
            return !filters.contains { $0.includes(name) }
        }
    }

    public static func digest(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    static func digest(path: String) -> Data? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return digest(data)
    }
}
