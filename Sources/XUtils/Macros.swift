/// Adds `static let all`, listing the stored static properties of the attached type or extension whose
/// type is the extended type itself, in declaration order. `all` has the same access level as the attached
/// declaration.
///
/// Properties inside `#if` blocks are only listed when their condition is met.
///
/// - Parameter keepSorted: Whether to warn about properties that aren't sorted by name, to keep the list
///   easy to scan.
@attached(member, names: named(all))
package macro CollectStatics(keepSorted: Bool = false) = #externalMacro(module: "XToolMacros", type: "CollectStaticsMacro")
