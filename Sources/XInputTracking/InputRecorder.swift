import ConcurrencyExtras
import Dependencies
import Foundation

/// Records the file system inputs that something is derived from.
///
/// Code that reads project files reports what it reads to `@Dependency(\.inputRecorder)`,
/// so that callers can later check whether those files have changed. See ``RecordedInputs``.
public final class InputRecorder: Sendable {
    private let state = LockIsolated(RecordedInputs())

    public init() {}

    public var inputs: RecordedInputs {
        state.value
    }

    /// Records that `path` was listed, producing `entries` (or `nil` if it couldn't be listed).
    public func recordListing(_ path: String, filter: any ListingFilter, entries: [String]?) {
        let listing = RecordedInputs.Listing(path: Self.normalize(path), filter: filter)
        let normalized = entries.map(listing.normalize)
        state.withValue { $0.listings[listing] = normalized }
    }

    /// Records that the existence of `path` was checked, and what it was found to be.
    public func recordProbe(_ path: String, kind: RecordedInputs.PathKind) {
        let path = Self.normalize(path)
        state.withValue { $0.probes[path] = kind }
    }

    /// Records that the existence of `path` was checked.
    public func recordProbe(_ path: String) {
        recordProbe(path, kind: RecordedInputs.PathKind(path: path))
    }

    /// Records that `path` was read (or written), with the given contents (`nil` if it couldn't be read).
    public func recordContents(_ path: String, data: Data?) {
        let path = Self.normalize(path)
        let digest = data.map(RecordedInputs.digest)
        state.withValue { $0.contents[path] = digest }
    }

    /// Records the current contents of `path`.
    public func recordContents(_ path: String) {
        recordContents(path, data: FileManager.default.contents(atPath: path))
    }

    public func merge(_ inputs: RecordedInputs) {
        state.withValue { $0.merge(inputs) }
    }

    private static func normalize(_ path: String) -> String {
        URL(filePath: path).standardizedFileURL.path
    }
}

private enum InputRecorderKey: DependencyKey {
    static let liveValue: InputRecorder? = nil
    static let testValue: InputRecorder? = nil
}

extension DependencyValues {
    /// Where to record the files that are read, if anywhere.
    public var inputRecorder: InputRecorder? {
        get { self[InputRecorderKey.self] }
        set { self[InputRecorderKey.self] = newValue }
    }
}
