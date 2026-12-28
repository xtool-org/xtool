/// Decides which entries of a directory are relevant to whatever listed it.
///
/// Adding or removing an entry that isn't included doesn't count as a change to the listing.
///
/// Filters are compared to tell listings apart, so a filter's properties should capture everything
/// that ``includes(_:)`` depends on.
public protocol ListingFilter: Hashable, Sendable {
    func includes(_ name: String) -> Bool
}

/// Includes entries that don't start with a dot.
public struct VisibleFilter: ListingFilter {
    public init() {}

    public func includes(_ name: String) -> Bool {
        !name.hasPrefix(".")
    }
}

extension ListingFilter where Self == VisibleFilter {
    /// Entries that don't start with a dot.
    public static var visible: Self { Self() }
}
