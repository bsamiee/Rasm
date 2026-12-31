internal import SwiftDiagnostics
internal import SwiftParser
internal import SwiftSyntax
internal import SwiftSyntaxBuilder
internal import SwiftSyntaxMacros

// --- [TYPES] ---------------------------------------------------------------------------

struct TaggedCodableMacro: ConformanceMacro {
    static func conformances(of declaration: AnnotatedDeclaration<EnumDeclSyntax>) throws(DiagnosticsError) -> [Conformance] {
        let (attribute, context, stated) = (declaration.attribute, declaration.context, declaration.stated)
        let directions = try attribute.directions()
        let missing = directions.filter { !stated.contains($0.witness) }
        let (discriminator, isCapitalized) = try (attribute.discriminator(), attribute.isCapitalized())
        let entries = missing.isEmpty ? [] : declaration.members.cases.map { Entry($0, discriminator: discriminator, isCapitalized: isCapitalized) }
        let fields = entries.flatMap(\.fields)
        let tags = Key.collisions(entries.map(\.tag), .duplicateTag) { "Tag '\($0)' names more than one case" }
        let keys = entries.flatMap { entry in Key.collisions(entry.siblings, .duplicateKey) { "Case '\(entry.element.name.unescaped)' writes key '\($0)' twice" } }
        let unread = missing.contains(.decode) ? fields.compactMap { $0.key == nil ? $0.parameter.defaultValue : nil } : []
        let anonymous = unread.map { Diagnostic(.anonymousDefault, at: $0.equal, "A defaulted payload needs a field name") }
        try context.report((tags + keys + anonymous).sorted { first, second in first.position < second.position })
        let types = fields.map { (type: $0.parameter.type, requirement: String?.none) }
        return directions.map { direction in
            declaration.coding(direction, types, keyedBy: "Encoding::StringCodingKey") { coder, container in
                switch direction {
                case .encode:
                    let arms = entries.map { $0.write(discriminator, to: coder, container, in: context) }
                    return ["switch self {"] + arms + ["}"]
                case .decode:
                    let tag = context.makeUniqueName("tag")
                    let arms = entries.map { $0.read(discriminator, from: coder, container) }
                    let description = #""\(\#(tag)) is not a valid \(Self.self)""#
                    let unknown = "throw Swift::DecodingError.dataCorruptedError(forKey: \(discriminator.literal), in: \(container), debugDescription: \(description))"
                    return ["let \(tag) = try \(container).decode(Swift::String.self, forKey: \(discriminator.literal))", "switch \(tag) {"] + arms + ["default:", unknown, "}"]
                }
            }
        }
    }
}

private struct Entry {
    let element: EnumCaseElementSyntax
    let tag: Key
    let fields: [(key: Key?, parameter: EnumCaseParameterSyntax)]
    let siblings: [Key]

    init(_ element: EnumCaseElementSyntax, discriminator: Key, isCapitalized: Bool) {
        let name = element.name.unescaped
        let labels = element.parameters.map { parameter -> TokenSyntax? in parameter.label ?? (parameter.secondName?.tokenKind == .wildcard ? nil : parameter.secondName) }
        let isNumbered = labels.count { $0 == nil } > 1
        self.element = element
        tag = Key(isCapitalized ? name.prefix(1).uppercased() + name.dropFirst() : name, at: element.name)
        fields = zip(element.parameters, labels).enumerated().map { index, field -> (key: Key?, parameter: EnumCaseParameterSyntax) in
            let (parameter, label) = field
            let position = isNumbered ? Key("_\(index)", at: parameter) : nil
            return (key: label.map { Key($0.unescaped, at: $0) } ?? position, parameter: parameter)
        }
        siblings = [discriminator] + fields.compactMap(\.key)
    }

    func write(_ discriminator: Key, to encoder: TokenSyntax, _ container: TokenSyntax, in context: some MacroExpansionContext) -> String {
        element.arm(in: context) { values in
            let writes = zip(fields, values).map { field, value -> String in
                let omitsNil = field.parameter.defaultValue?.value.is(NilLiteralExprSyntax.self) ?? true
                let method = omitsNil ? "encodeIfPresent" : "encode"
                let keyed: String? = field.key.map { "try \(container).\(method)(\(value), forKey: \($0.literal))" }
                return keyed ?? "try \(encoder).encodePayload(\(value), besides: \(ExprSyntax(literal: siblings.map(\.name))))"
            }
            return ["try \(container).encode(\(tag.literal), forKey: \(discriminator.literal))"] + writes
        }
    }

    func read(_: Key, from decoder: TokenSyntax, _ container: TokenSyntax) -> String {
        let values = fields.map { key, parameter -> String in
            let type = "(\(parameter.type.trimmed)).self"
            let fallback: String = parameter.defaultValue.map { ", default: \($0.value.trimmed)" } ?? ""
            let keyed: String? = key.map { "\(container).decode(forKey: \($0.literal), as: \(type)\(fallback))" }
            return keyed ?? "\(decoder).decodePayload(\(type), besides: \(ExprSyntax(literal: siblings.map(\.name))))"
        }
        return "case \(tag.literal):\nself = \(values.isEmpty ? "" : "try ")\(element.applied(to: values))"
    }
}

private struct Key {
    let name: String
    let source: Syntax

    init(_ name: String, at source: some SyntaxProtocol) { (self.name, self.source) = (name, Syntax(source)) }

    var literal: String { StringLiteralExprSyntax(content: name).description }

    static func collisions(_ keys: [Self], _ id: CodingDiagnostic.ID, _ message: (String) -> String) -> [Diagnostic] {
        let firstUses = Dictionary(keys.map { ($0.name, $0.source) }) { first, _ in first }
        return keys.compactMap { key in
            firstUses[key.name].flatMap { first in
                first == key.source ? nil : Diagnostic(id, at: key.source, message(key.name), notes: [Note(node: first, message: MacroExpansionNoteMessage("First use of '\(key.name)'"))])
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AttributeSyntax {
    fileprivate func directions() throws(DiagnosticsError) -> [CodingDirection] {
        let name = attributeName.as(IdentifierTypeSyntax.self)?.name ?? attributeName.as(MemberTypeSyntax.self)?.name ?? atSign
        return switch name.unescaped {
        case "TaggedEncodable": [.encode]
        case "TaggedDecodable": [.decode]
        case "TaggedCodable": [.encode, .decode]
        case let unknown: throw DiagnosticsError(.invalidAttribute, at: name, "Unknown tagged coding attribute '@\(unknown)'")
        }
    }

    fileprivate func discriminator() throws(DiagnosticsError) -> Key {
        let stated = argument("tag")
        return switch (stated, stated?.as(StringLiteralExprSyntax.self)?.representedLiteralValue) {
        case (nil, _): Key("_tag", at: atSign)
        case (let stated?, let name?): Key(name, at: stated)
        case (let stated?, nil): throw DiagnosticsError(.invalidTag, at: stated, "The tag key must be a string literal")
        }
    }

    fileprivate func isCapitalized() throws(DiagnosticsError) -> Bool {
        let scopes = ["", "TagCasing", "Encoding.TagCasing", "Encoding::TagCasing"]
        let (declared, capitalized) = (scopes.map { "\($0).declared" }, scopes.map { "\($0).capitalized" })
        let stated = argument("cases")
        return switch (stated, stated?.source) {
        case (nil, _): false
        case (_, let text?) where declared.contains(text): false
        case (_, let text?) where capitalized.contains(text): true
        case (let stated?, _): throw DiagnosticsError(.invalidCasing, at: stated, "The casing must be .declared or .capitalized")
        }
    }

    private func argument(_ name: String) -> ExprSyntax? { arguments?.as(LabeledExprListSyntax.self)?.first { $0.label?.unescaped == name }?.expression }
}
