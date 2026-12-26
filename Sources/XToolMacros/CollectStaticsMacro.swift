import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxMacros

/// Adds `static let all`, listing the stored static properties of the attached type or extension whose
/// type is the extended type itself, in declaration order. `all` has the same access level as the attached
/// declaration.
///
/// Properties inside `#if` blocks are only listed when their condition is met.
///
/// With `keepSorted: true`, warns about properties that aren't sorted by name, to keep the list easy to scan.
public struct CollectStaticsMacro: MemberMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingMembersOf declaration: some DeclGroupSyntax,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard let typeName = typeName(of: declaration) else {
            throw MacroExpansionErrorMessage("@\(node.attributeName.trimmedDescription) must be attached to a type or extension")
        }
        let groups = groups(in: declaration.memberBlock.members, typeName: typeName)
        if try keepSorted(node) {
            diagnoseUnsorted(groups.flatMap(\.names), in: context)
        }
        let access = accessModifier(of: declaration).map { "\($0) " } ?? ""
        let property = "\(access)static let all: [\(typeName)]"
        if groups.allSatisfy({ !$0.isConditional }) {
            return ["\(raw: property) = \(raw: arrayLiteral(groups.flatMap(\.names)))"]
        }
        // array literals can't contain #if
        return ["""
        \(raw: property) = {
        var all: [\(raw: typeName)] = []
        \(raw: statements(for: groups))
        return all
        }()
        """]
    }

    /// Consecutive properties, or an `#if` block that contains some.
    private enum Group {
        case properties([TokenSyntax])
        /// Each clause starts with e.g. `#if os(macOS)` or `#else`.
        case conditional([(header: String, groups: [Group])])

        var names: [TokenSyntax] {
            switch self {
            case .properties(let names): names
            case .conditional(let clauses): clauses.flatMap { $0.groups.flatMap(\.names) }
            }
        }

        var isConditional: Bool {
            if case .conditional = self { true } else { false }
        }
    }

    private static func groups(in members: MemberBlockItemListSyntax, typeName: String) -> [Group] {
        var groups: [Group] = []
        for member in members {
            if let ifConfig = member.decl.as(IfConfigDeclSyntax.self) {
                let group = Group.conditional(ifConfig.clauses.map { clause in
                    let header = [clause.poundKeyword.text, clause.condition?.trimmedDescription].compactMap(\.self)
                    let members = clause.elements?.as(MemberBlockItemListSyntax.self)
                    return (header.joined(separator: " "), members.map { self.groups(in: $0, typeName: typeName) } ?? [])
                })
                if !group.names.isEmpty { groups.append(group) }
                continue
            }
            let names = properties(declaredBy: member, typeName: typeName)
            guard !names.isEmpty else { continue }
            if case .properties(let previous) = groups.last {
                groups[groups.count - 1] = .properties(previous + names)
            } else {
                groups.append(.properties(names))
            }
        }
        return groups
    }

    private static func properties(declaredBy member: MemberBlockItemSyntax, typeName: String) -> [TokenSyntax] {
        guard let variable = member.decl.as(VariableDeclSyntax.self),
              variable.modifiers.contains(where: { $0.name.tokenKind == .keyword(.static) })
        else { return [] }
        return variable.bindings.compactMap { binding in
            guard binding.accessorBlock == nil,
                  let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier,
                  isOfType(binding, named: typeName)
            else { return nil }
            return name
        }
    }

    private static func arrayLiteral(_ names: [TokenSyntax]) -> String {
        "[\n" + names.map { "    .\($0.text),\n" }.joined() + "]"
    }

    /// Statements that append the properties in `groups` to `all`.
    private static func statements(for groups: [Group]) -> String {
        groups.map { group in
            switch group {
            case .properties(let names):
                return "all += \(arrayLiteral(names))"
            case .conditional(let clauses):
                return clauses.map { "\($0.header)\n\(statements(for: $0.groups))\n" }.joined() + "#endif"
            }
        }.joined(separator: "\n")
    }

    private static func diagnoseUnsorted(_ names: [TokenSyntax], in context: some MacroExpansionContext) {
        for (previous, name) in zip(names, names.dropFirst()) where name.text < previous.text {
            context.diagnose(Diagnostic(
                node: name,
                message: MacroExpansionWarningMessage(
                    "'\(name.text)' should be declared before '\(previous.text)' to keep them sorted"
                )
            ))
        }
    }

    /// The value of the `keepSorted` argument, which defaults to `false`.
    private static func keepSorted(_ node: AttributeSyntax) throws -> Bool {
        guard case .argumentList(let arguments) = node.arguments,
              let argument = arguments.first(where: { $0.label?.text == "keepSorted" })
        else { return false }
        guard let literal = argument.expression.as(BooleanLiteralExprSyntax.self) else {
            throw MacroExpansionErrorMessage("keepSorted must be a Boolean literal")
        }
        return literal.literal.tokenKind == .keyword(.true)
    }

    private static let accessModifiers: Set<Keyword> = [.public, .package, .internal, .fileprivate, .private]

    private static func accessModifier(of declaration: some DeclGroupSyntax) -> String? {
        declaration.modifiers.first { modifier in
            guard case .keyword(let keyword) = modifier.name.tokenKind else { return false }
            return accessModifiers.contains(keyword)
        }?.name.text
    }

    private static func typeName(of declaration: some DeclGroupSyntax) -> String? {
        if let extensionDecl = declaration.as(ExtensionDeclSyntax.self) {
            return extensionDecl.extendedType.trimmedDescription
        }
        return declaration.asProtocol(NamedDeclSyntax.self)?.name.trimmedDescription
    }

    /// Whether the binding is annotated with the type, or initialized by calling one of its initializers.
    private static func isOfType(_ binding: PatternBindingSyntax, named typeName: String) -> Bool {
        if let annotation = binding.typeAnnotation {
            return [typeName, "Self"].contains(annotation.type.trimmedDescription)
        }
        guard let call = binding.initializer?.value.as(FunctionCallExprSyntax.self) else {
            return false
        }
        let callee = call.calledExpression.trimmedDescription
        return [typeName, "Self", ".init", "\(typeName).init", "Self.init"].contains(callee)
    }
}
