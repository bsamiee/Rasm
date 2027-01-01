internal import SwiftDiagnostics
internal import SwiftParser
internal import SwiftSyntax
internal import SwiftSyntaxBuilder
internal import SwiftSyntaxMacros

// --- [TYPES] ---------------------------------------------------------------------------

struct TaggedCodableMacro: ConformanceMacro {
    static func conformances(of declaration: AnnotatedDeclaration<EnumDeclSyntax>) throws(DiagnosticsError) -> [Conformance] {
        let context = declaration.context
        let (directions, discriminator, isCapitalized) = try declaration.attribute.taggedCoding()
        let missing = directions.filter { !declaration.stated.contains($0) }
        let decoding = missing.contains(.decode)
        let entries = missing.isEmpty ? [] : declaration.members.cases.map { Entry($0, discriminator: discriminator, isCapitalized: isCapitalized, decoding: decoding) }
        let tags = Key.collisions(entries.lazy.map(\.tag), .duplicateTag) { "Tag '\($0)' names more than one case" }
        try context.report((tags + entries.flatMap(\.diagnostics)).sorted { first, second in first.position < second.position })
        let requirements = declaration.requirements(for: entries.lazy.flatMap(\.fields).map { ($0.parameter.type, nil) })
        return directions.map { direction in
            declaration.coding(direction, requirements, keyedBy: direction == .encode && entries.isEmpty ? nil : "Encoding::StringCodingKey") { coder, container in
                switch direction {
                case .encode:
                    let arms = entries.map { $0.write(discriminator, to: coder, container, in: context) }
                    return ["switch self {"] + arms + ["}"]
                case .decode:
                    let tag = context.makeUniqueName("tag")
                    let arms = entries.map { $0.read(from: coder, container) }
                    let description = #""\(\#(tag)) is not a valid \(Self.self)""#
                    let unknown = "throw Swift::DecodingError.dataCorruptedError(forKey: \(discriminator.literal), in: \(container), debugDescription: \(description))"
                    return ["let \(tag) = try \(container).decode(Swift::String.self, forKey: \(discriminator.literal))", "switch \(tag) {"] + arms + ["default:", unknown, "}"]
                }
            }
        }
    }
}

private struct Entry {
    enum Location {
        case keyed(StringLiteralExprSyntax)
        case payload(ArrayExprSyntax)
    }

    let element: EnumCaseElementSyntax
    let tag: Key
    let fields: [(location: Location, parameter: EnumCaseParameterSyntax)]
    let diagnostics: [Diagnostic]

    init(_ element: EnumCaseElementSyntax, discriminator: Key, isCapitalized: Bool, decoding: Bool) {
        let name = element.name.unescaped
        self.element = element
        tag = Key(isCapitalized ? name.prefix(1).uppercased() + name.dropFirst() : name, at: element.name)
        let parameters = element.parameters.map { parameter in
            let label = parameter.label ?? (parameter.secondName?.tokenKind == .wildcard ? nil : parameter.secondName)
            return (key: label.map { Key($0.unescaped, at: $0) }, parameter: parameter)
        }
        let anonymous = parameters.compactMap { $0.key == nil ? $0.parameter : nil }
        let resolved: [(key: Key?, parameter: EnumCaseParameterSyntax)] =
            anonymous.count > 1 ? parameters.enumerated().map { index, field in (field.key ?? Key("_\(index)", at: field.parameter), field.parameter) } : parameters
        let siblings = [discriminator] + resolved.lazy.compactMap(\.key)
        let duplicates = Key.collisions(siblings, .duplicateKey) { "Case '\(name)' writes key '\($0)' twice" }
        let unread = decoding && anonymous.count == 1 ? anonymous.first?.defaultValue : nil
        diagnostics = duplicates + (unread.map { [Diagnostic(.anonymousDefault, at: $0.equal, "A defaulted payload needs a field name")] } ?? [])
        fields = resolved.map { key, parameter in
            let location = key.map { Location.keyed($0.literal) } ?? .payload(siblings.makeLiteralSyntax())
            return (location, parameter)
        }
    }

    func write(_ discriminator: Key, to encoder: TokenSyntax, _ container: TokenSyntax, in context: some MacroExpansionContext) -> String {
        element.arm(in: context) { values in
            let writes = zip(fields, values).lazy.map { field, value -> String in
                switch field.location {
                case .keyed(let key):
                    let omitsNil = field.parameter.defaultValue?.value.is(NilLiteralExprSyntax.self) ?? true
                    return "try \(container).\(omitsNil ? "encodeIfPresent" : "encode")(\(value), forKey: \(key))"
                case .payload(let siblings): return "try \(encoder).encodePayload(\(value), besides: \(siblings))"
                }
            }
            return ["try \(container).encode(\(tag.literal), forKey: \(discriminator.literal))"] + writes
        }
    }

    func read(from decoder: TokenSyntax, _ container: TokenSyntax) -> String {
        let values = fields.map { location, parameter -> String in
            let type = "(\(parameter.type.trimmed)).self"
            switch location {
            case .keyed(let key):
                let fallback = parameter.defaultValue.map { ", default: \($0.value.trimmed)" } ?? ""
                return "\(container).decode(forKey: \(key), as: \(type)\(fallback))"
            case .payload(let siblings): return "\(decoder).decodePayload(\(type), besides: \(siblings))"
            }
        }
        return "case \(tag.literal):\nself = \(values.isEmpty ? "" : "try ")\(element.applied(to: values))"
    }
}

private struct Key: ExpressibleByLiteralSyntax {
    let name: String
    let source: Syntax
    let literal: StringLiteralExprSyntax

    init(_ name: String, at source: some SyntaxProtocol) { (self.name, self.source, literal) = (name, Syntax(source), name.makeLiteralSyntax()) }

    func makeLiteralSyntax() -> StringLiteralExprSyntax { literal }

    static func collisions(_ keys: some Collection<Self>, _ id: CodingDiagnostic.ID, _ message: (String) -> String) -> [Diagnostic] {
        keys.count < 2
            ? []
            : Dictionary(grouping: keys, by: \.name).values.flatMap { uses in
                uses.dropFirst().map { key in Diagnostic(id, at: key.source, message(key.name), notes: [Note(node: uses[0].source, message: MacroExpansionNoteMessage("First use of '\(key.name)'"))]) }
            }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AttributeSyntax {
    fileprivate func taggedCoding() throws(DiagnosticsError) -> (directions: [CodingDirection], discriminator: Key, isCapitalized: Bool) {
        let name = attributeName.lastToken(viewMode: .sourceAccurate) ?? atSign
        let directions: [CodingDirection] =
            switch name.unescaped {
            case "TaggedEncodable": [.encode]
            case "TaggedDecodable": [.decode]
            case "TaggedCodable": CodingDirection.allCases
            case let unknown: throw DiagnosticsError(.invalidAttribute, at: name, "Unknown tagged coding attribute '@\(unknown)'")
            }
        let options = arguments?.as(LabeledExprListSyntax.self)
        let tag = options?.first { $0.label?.unescaped == "tag" }?.expression
        let discriminator =
            switch (tag, tag?.as(StringLiteralExprSyntax.self)?.representedLiteralValue) {
            case (nil, _): Key("_tag", at: atSign)
            case (let stated?, let name?): Key(name, at: stated)
            case (let stated?, nil): throw DiagnosticsError(.invalidTag, at: stated, "The tag key must be a string literal")
            }
        let stated = options?.first { $0.label?.unescaped == "cases" }?.expression
        let member = stated?.as(MemberAccessExprSyntax.self)
        let casing = member?.base.map { $0.name(in: "Encoding") == "TagCasing" } ?? true
        let isCapitalized =
            switch (stated, casing, member?.declName.baseName.unescaped) {
            case (nil, _, _), (_, true, "declared"): false
            case (_, true, "capitalized"): true
            case (let stated?, _, _): throw DiagnosticsError(.invalidCasing, at: stated, "The casing must be .declared or .capitalized")
            }
        return (directions, discriminator, isCapitalized)
    }
}
