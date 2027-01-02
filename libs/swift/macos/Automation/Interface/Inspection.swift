public import AccessibilityControl
internal import Algorithms
public import AppKit
internal import Applications
internal import Desktop
public import Encoding
internal import MemberwiseInit
internal import OrderedCollections
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

extension InterfaceQuery {
    @MemberwiseInit(.public) public struct Inspection: Decodable, Sendable {
        public enum XML: String, Decodable, Sendable {
            case metadata
            case unprotected

            fileprivate func content(relating relationships: [NSAccessibility.Attribute]) -> Hierarchy<Element>.XMLContent {
                switch self {
                case .metadata: .metadata(.init(relationships: Set(relationships), flags: [.containsProtectedContent], actions: [.press]))
                case .unprotected: .all
                }
            }
        }

        private enum CodingKeys: CodingKey {
            case attributes, relationships, excludedAttributes, excludedRoles, maxDepth, maxNodes, maxArrayCount, arrayOffsets, details, checkingSettable, xml

            static let allAttributes = "allAttributes"
        }

        public struct Result: Encodable, Sendable {
            public struct Node: Encodable, Sendable {
                public struct Action: Encodable, Sendable {
                    public let identifier: String
                    public let description: EncodedResult<String?>?

                    public var action: NSAccessibility.Action { NSAccessibility.Action(rawValue: identifier) }
                }

                public let reference: ElementReference
                public let depth: Int
                public let source: Hierarchy<Element>.Source
                public let frame: CGRect?
                public let attributes: [Results.Attribute]
                public let edges: [Results.Attribute]
                public let actions: EncodedResult<[Action]>?
                public let parameterizedAttributes: EncodedResult<[String]>?
                public let limits: [TraversalLimit]
                public let error: EncodedError?
                public var attributeNames: EncodedResult<[String]>? = nil
                public var writability: [String: EncodedResult<Bool>]? = nil
            }

            public let root: ElementReference
            public let nodes: [Node]
            public let unbound: Int
            public let xml: String?
        }

        public var attributes: [NSAccessibility.Attribute]? = nil
        public var relationships: [NSAccessibility.Attribute]? = nil
        public var excludedAttributes: Set<NSAccessibility.Attribute> = []
        public var excludedRoles: Set<NSAccessibility.Role> = []
        public var maxDepth: Int? = nil
        public var maxNodes: Int? = nil
        public var maxArrayCount: Int? = nil
        public var arrayOffsets: [NSAccessibility.Attribute: Int] = [:]
        public var details: Set<ElementSnapshotRequest.Detail>? = nil
        public var includingAllAttributes = false
        public var checkingSettable: [NSAccessibility.Attribute] = []
        public var xml: XML? = nil

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            var requested = try fields.decodeIfPresent(Set<String>.self, forKey: .details)
            let includingAllAttributes = requested?.remove(CodingKeys.allAttributes) != nil
            let details = try requested.map { values in Set(try values.map { try ElementSnapshotRequest.Detail(rawValue: $0).required() }) }
            func names(_ key: CodingKeys) throws(any Error) -> [NSAccessibility.Attribute]? { try fields.decodeIfPresent([String].self, forKey: key)?.map(NSAccessibility.Attribute.init(rawValue:)) }
            try self.init(
                attributes: names(.attributes), relationships: names(.relationships), excludedAttributes: Set(names(.excludedAttributes) ?? []),
                excludedRoles: Set(fields.decode(forKey: .excludedRoles, as: [String].self, default: []).map(NSAccessibility.Role.init(rawValue:))), maxDepth: fields.decode(forKey: .maxDepth),
                maxNodes: fields.decode(forKey: .maxNodes), maxArrayCount: fields.decode(forKey: .maxArrayCount),
                arrayOffsets: fields.decode(forKey: .arrayOffsets, as: [String: Int].self, default: [:]).keyed(as: NSAccessibility.Attribute.init(rawValue:)), details: details,
                includingAllAttributes: includingAllAttributes, checkingSettable: names(.checkingSettable) ?? [], xml: fields.decode(forKey: .xml))
        }

        fileprivate func hierarchyRequest(for root: Root, policy: SessionPolicy) throws(AutomationError) -> Hierarchy<Element>.Request {
            let identity: [NSAccessibility.Attribute] = [.role, .subrole, .identifier, .title, .description]
            let (attributes, details, depth): ([NSAccessibility.Attribute], Set<ElementSnapshotRequest.Detail>, Int) =
                switch root {
                case .point: (identity + [.help, .position, .size, .enabled, .focused], [.actionDescriptions], relationships == nil ? 0 : 1)
                case .application, .window, .focused, .element: (identity, [], 1)
                }
            let levels = maxDepth ?? depth
            let limit = maxNodes ?? InterfaceQuery.defaultLimit
            let page = min(policy.limits.nodes, maxArrayCount ?? InterfaceQuery.defaultLimit)
            let maximum = policy.limits.projectedAttributes
            let links = (relationships ?? (levels == 0 ? [] : [.children])).filter { !excludedAttributes.contains($0) }
            let probes = contentProtectionAttributes.elements + (excludedRoles.isEmpty ? [] : [.role])
            let reserved = Set(probes).union(links)
            let isBounded = levels >= 0 && limit >= 1 && page >= 0 && max(reserved.count, checkingSettable.count) <= maximum && arrayOffsets.values.allSatisfy { $0 >= 0 }
            try AutomationError.catching {
                try AccessibilityError.require(policy.limits.references > 0, .incomplete(.results))
                try AccessibilityError.require(policy.limits.nodes != 0, .incomplete(.nodes))
            }
            try AutomationError.require(
                isBounded && Set(links).isDisjoint(with: contentProtectionAttributes.elements + [.role]) && (self.attributes == nil || !includingAllAttributes),
                .invalidStep(field: .range, rules: [.invalidQueryBounds(maxProjectedAttributes: maximum)]))
            return .init(
                element: .init(
                    attributes: includingAllAttributes ? nil : self.attributes ?? attributes, details: self.details ?? details, checkingSettable: checkingSettable, excludingProtectedContent: true),
                requiredAttributes: probes, relationships: links, excludingAttributes: excludedAttributes, excludingRoles: excludedRoles, arrayOffsets: arrayOffsets,
                bounds: .init(
                    depth: levels, nodes: min(policy.limits.nodes, policy.limits.references, limit), attributes: maximum - reserved.count, items: page,
                    boundaryReferences: relationships == nil ? 0 : page), timeout: policy.requests.messagingTimeout)
        }
    }
}

extension InterfaceQuery.Match {
    fileprivate func bindReferences(_ references: [Element: ElementReference], inspecting node: Hierarchy<Element>.Node) -> InterfaceQuery.Inspection.Result.Node? {
        references[target].map { reference in
            let frame = node.snapshot.frame?.finiteNonEmpty
            let (values, edges) = attributes.partitioned { node.relationships.contains($0.name) }
            let match = InterfaceQuery.Results.Match(reference: reference, attributes: values.map { $0.bind(references) }, metadata: metadata)
            return .init(
                reference: reference, depth: node.depth, source: node.source, frame: frame, attributes: match.attributes, edges: edges.map { $0.bind(references) }, actions: match.actions,
                parameterizedAttributes: match.parameterizedAttributes, limits: limits, error: node.error.map { EncodedError(AutomationError($0)) }, attributeNames: match.attributeNames,
                writability: match.writability)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InterfaceQuery.Results.Match {
    init(reference: ElementReference, attributes: [InterfaceQuery.Results.Attribute], metadata: ElementMetadata?) {
        self.reference = reference
        self.attributes = attributes
        func names<Name: RawRepresentable<String>>(_ result: Result<[Name], AccessibilityError>?) -> EncodedResult<[String]>? {
            result.map { EncodedResult($0.map { $0.map(\.rawValue) }.mapError(AutomationError.init)) }
        }
        attributeNames = names(metadata?.attributeNames)
        parameterizedAttributes = names(metadata?.parameterizedAttributeNames)
        actions = metadata?.actions.map { result in
            EncodedResult(
                result.map { offered in
                    offered.map { action in
                        InterfaceQuery.Inspection.Result.Node.Action(identifier: action.rawValue, description: metadata?.descriptions?[action].map { EncodedResult($0.mapError(AutomationError.init)) })
                    }
                }.mapError(AutomationError.init))
        }
        writability = metadata?.writability.nonEmpty.map { answers in
            Dictionary(uniqueKeysWithValues: answers.map { name, result in (name.rawValue, EncodedResult(result.mapError(AutomationError.init))) })
        }
    }
}

extension ApplicationSession {
    func inspect(_ inspection: InterfaceQuery.Inspection, under source: InterfaceQuery.Root) async throws(AutomationError) -> InterfaceQuery.Results {
        let request = try inspection.hierarchyRequest(for: source, policy: policy)
        let root = try await queryRoot(source)
        try requireOpen()
        let asked = accessibility.currentInstant()
        let scope = instance.process
        let graph = try await AutomationError.catching {
            try await root.bound(to: accessibility).hierarchy(request, allowing: { SessionElement($0)?.isCurrent(in: scope) == true }, expanding: { $0.snapshot.canDisclose })
        }
        try requireCurrent(source, target: root, since: asked)
        let hidden = request.excludingAttributes.union(request.element.attributes.map { Set(request.requiredAttributes).subtracting($0) } ?? [])
        let projected = graph.nodes.map { node in
            let withheld = InterfaceQuery.Results.Observation<Element>(withholding: node.snapshot.isProtected)
            let fields = node.fields.compactMap { field in hidden.contains(field.name) ? nil : InterfaceQuery.Results.Field(field, limit: request.bounds.items, withheld: withheld) }
            return InterfaceQuery.Match(target: node.id, attributes: fields, metadata: withheld == nil ? node.metadata : nil, limits: node.limits)
        }
        let identities = OrderedSet([graph.root]).union(projected.lazy.map(\.target)).union(projected.lazy.flatMap(\.references))
        let (references, cuts) = bind(identities)
        let reference = try AutomationError.require(references[graph.root], or: .system(.noSuchProcess))
        let xml = try inspection.xml.map { selection throws(AutomationError) in
            try AutomationError.catching {
                try graph.xml(
                    content: selection.content(relating: request.relationships), options: [], including: { references[$0] != nil },
                    includingField: { element, position in graph[element].map { !hidden.contains($0.fields[position].name) } == true })
            }
        }
        let nodes = zip(graph.nodes, projected).compactMap { node, match in match.bindReferences(references, inspecting: node) }
        let limits = OrderedSet(graph.limits).union(cuts)
        let result = InterfaceQuery.Inspection.Result(root: reference, nodes: nodes, unbound: identities.count - references.count, xml: xml)
        return .init(matches: [], visited: graph.visited, limits: limits.elements, inspection: result)
    }
}
