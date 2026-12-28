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
        public enum Detail: String, Decodable, Hashable, Sendable {
            case allAttributes
            case attributeNames
            case actions
            case actionDescriptions
            case parameterizedAttributes

            var snapshotDetail: ElementSnapshotRequest.Details {
                switch self {
                case .attributeNames: .attributeNames
                case .actions: .actions
                case .actionDescriptions: .actionDescriptions
                case .parameterizedAttributes: .parameterizedAttributes
                case .allAttributes: []
                }
            }
        }

        public enum XML: String, Decodable, Sendable {
            case metadata
            case unprotected

            fileprivate var content: Hierarchy<Element>.XMLContent {
                switch self {
                case .metadata: .metadata
                case .unprotected: .unprotected
                }
            }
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

        public var attributes: [String]? = nil
        public var relationships: [String]? = nil
        public var excludedAttributes: [String]? = nil
        public var excludedRoles: [String]? = nil
        public var maxDepth: Int? = nil
        public var maxNodes: Int? = nil
        public var maxArrayCount: Int? = nil
        public var arrayOffsets: [String: Int]? = nil
        public var details: Set<Detail>? = nil
        public var checkingSettable: [String]? = nil
        public var xml: XML? = nil

        fileprivate func hierarchyRequest(for root: Root, policy: SessionPolicy) throws(AutomationError) -> Hierarchy<Element>.Request {
            let identity: [NSAccessibility.Attribute] = [.role, .subrole, .identifier, .title, .description]
            let defaults: (attributes: [NSAccessibility.Attribute], details: Set<Detail>) =
                switch root {
                case .point: (identity + [.help, .position, .size, .enabled, .focused], [.actionDescriptions])
                default: (identity, [])
                }
            let depth =
                switch (maxDepth, root, relationships) {
                case (nil, .point, nil): 0
                default: maxDepth ?? 1
                }
            let limit = maxNodes ?? InterfaceQuery.defaultLimit
            let page = min(policy.walkBudget, maxArrayCount ?? InterfaceQuery.defaultLimit)
            let maximum = policy.maxProjectedAttributes
            let details = details ?? defaults.details
            let writable = checkingSettable?.map(NSAccessibility.Attribute.init(rawValue:)) ?? []
            let excluded = Set(excludedAttributes?.map(NSAccessibility.Attribute.init(rawValue:)) ?? [])
            let (navigation, boundary): ([NSAccessibility.Attribute], Int) =
                switch (relationships, depth) {
                case (let names?, _): (names.map(NSAccessibility.Attribute.init(rawValue:)), page)
                case (nil, 0): ([], 0)
                case (nil, _): ([.children], 0)
                }
            let links = OrderedSet(navigation).subtracting(excluded)
            let roles = Set(excludedRoles?.map(NSAccessibility.Role.init(rawValue:)) ?? [])
            let offsets = Dictionary(uniqueKeysWithValues: (arrayOffsets ?? [:]).map { (NSAccessibility.Attribute(rawValue: $0.key), $0.value) })
            let probes = InterfaceQuery.protectionAttributes + [NSAccessibility.Attribute.role].filter { _ in !roles.isEmpty }
            let reserved = Set(probes).union(links)
            let invalid = AutomationError.invalidStep(field: .range, rules: [.invalidQueryBounds(maxProjectedAttributes: maximum)])
            let selected: [NSAccessibility.Attribute]? =
                switch (attributes, details.contains(.allAttributes)) {
                case (nil, true): nil
                case (nil, false): defaults.attributes
                case (let names?, false): names.map(NSAccessibility.Attribute.init(rawValue:))
                case (.some, true): throw invalid
                }
            return switch (depth, limit, page, policy.handleLimit) {
            case (_, _, _, ...0): throw AutomationError(AccessibilityError.incomplete(.results))
            case _ where policy.walkBudget == 0: throw AutomationError(AccessibilityError.incomplete(.nodes))
            case (0..., 1..., 0..., _)
            where max(reserved.count, writable.count) <= maximum && offsets.values.allSatisfy({ $0 >= 0 }) && Set(links).isDisjoint(with: InterfaceQuery.protectionAttributes + [.role]):
                .init(
                    attributes: selected, requiredAttributes: probes, relationships: links.elements, excludingAttributes: excluded, excludingRoles: roles, maxDepth: depth,
                    maxNodes: min(policy.walkBudget, policy.handleLimit, limit), maxAttributes: maximum - reserved.count, maxArrayCount: page, maxBoundaryReferences: boundary, arrayOffsets: offsets,
                    timeout: policy.messagingTimeout, excludingProtectedContent: true, details: .init(details.map(\.snapshotDetail)), checkingSettable: writable)
            default: throw invalid
            }
        }
    }
}

private struct ProjectedNode {
    let node: Hierarchy<Element>.Node
    let fields: [InterfaceQuery.Results.Field<Element>]
    let links: Set<NSAccessibility.Attribute>
    let content: Hierarchy<Element>.Node?
    let frame: CGRect?
    let limits: [TraversalLimit]

    init(_ node: Hierarchy<Element>.Node, request: Hierarchy<Element>.Request) {
        let protection = Self.protection(node)
        let available = node.fields.keyed(by: \.name)
        let links = Set(request.relationships)
        let names = OrderedSet(request.attributes ?? node.fields.map(\.name)).subtracting(links).subtracting(request.excludingAttributes)
        let required = Set(request.requiredAttributes)
        let optional = names.subtracting(required)
        let allowed = required.union(optional.prefix(request.maxAttributes))
        let ordered = names.filter(allowed.contains) + request.relationships
        limits =
            switch optional.count {
            case let count where count > request.maxAttributes && !node.limits.contains(.attributes): node.limits + [.attributes]
            default: node.limits
            }
        let projected: [InterfaceQuery.Results.Field<Element>] = ordered.map { name in
            let field = available[name] ?? .init(name: name, observation: .missing)
            return .init(field, limit: request.maxArrayCount, protection: protection)
        }
        self.node = node
        self.links = links
        content = protection == nil ? node : nil
        fields = projected
        let values: [NSAccessibility.Attribute: AttributeValue<Element>] = projected.keyed(by: \.name).compactMapValues { $0.observation.value }
        frame =
            switch values.frame {
            case let bounds? where bounds.isFiniteNonEmpty: bounds
            default: nil
            }
    }

    var references: [Element] { fields.compactMap { $0.observation.value }.flatMap(\.references) }

    static func canExpand(_ node: Hierarchy<Element>.Node) -> Bool { protection(node) == nil }

    private static func protection(_ node: Hierarchy<Element>.Node) -> InterfaceQuery.Results.Observation<Element>? {
        let read = { (name: NSAccessibility.Attribute) -> InterfaceQuery.Results.Observation<Element> in
            switch node.fields.first(where: { $0.name == name }) {
            case let field?: field.error.map(InterfaceQuery.Results.Observation.init) ?? .init(field.observation)
            case nil: .missing
            }
        }
        return InterfaceQuery.Results.Observation<Element>.contentProtection(subrole: read(.subrole), marking: read(.containsProtectedContent))
    }

    func bindReferences(_ references: [Element: ElementReference]) -> InterfaceQuery.Inspection.Result.Node? {
        references[node.id].map { reference in
            let (attributes, edges) = fields.partitioned { links.contains($0.name) }
            let match = InterfaceQuery.Results.Match(reference: reference, attributes: attributes.map { $0.bind(references) }, metadata: content?.metadata)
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
        writability =
            switch metadata?.writability {
            case let answers? where !answers.isEmpty: Dictionary(uniqueKeysWithValues: answers.map { name, result in (name.rawValue, EncodedResult(result.mapError(AutomationError.init))) })
            default: nil
            }
    }
}

extension ApplicationSession {
    func inspect(_ inspection: InterfaceQuery.Inspection, under source: InterfaceQuery.Root) async throws(AutomationError) -> InterfaceQuery.Results {
        let request = try inspection.hierarchyRequest(for: source, policy: policy)
        let root = try await queryRoot(source)
        try requireOpen()
        let scope = instance.process
        let graph = try await AutomationError.catching {
            try await root.bound(to: accessibility).hierarchy(request, allowing: { SessionElement($0)?.isCurrent(in: scope) == true }, expanding: ProjectedNode.canExpand)
        }
        try requireOpen()
        let projected = graph.nodes.map { ProjectedNode($0, request: request) }
        let identities = OrderedSet([graph.root]).union(projected.map(\.node.id)).union(projected.flatMap(\.references))
        let (references, cuts) = bind(identities)
        let reference =
            switch references[graph.root] {
            case let reference?: reference
            case nil: throw AutomationError.system(.noSuchProcess)
            }
        let xml = try inspection.xml.map { selection throws(AutomationError) in
            let visible = projected.keyed(by: \.node.id).mapValues { Set($0.fields.map(\.name)) }
            var output = ""
            try AutomationError.catching {
                try graph.writeXML(
                    to: &output, content: selection.content, prettyPrinted: false, including: { references[$0] != nil }, includingField: { element, name in visible[element]?.contains(name) == true })
            }
            return output
        }
        let nodes = projected.compactMap { $0.bindReferences(references) }
        let limits = OrderedSet(graph.limits).union(projected.flatMap(\.limits)).union(cuts)
        let result = InterfaceQuery.Inspection.Result(root: reference, nodes: nodes, unbound: identities.count - references.count, xml: xml)
        return .init(matches: [], visited: graph.visited, limits: limits.elements, inspection: result)
    }
}
