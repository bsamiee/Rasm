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

            fileprivate var content: Hierarchy<Element>.XMLContent {
                switch self {
                case .metadata: .metadata
                case .unprotected: .unprotected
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

        public var attributes: [String]? = nil
        public var relationships: [String]? = nil
        public var excludedAttributes: [String]? = nil
        public var excludedRoles: [String]? = nil
        public var maxDepth: Int? = nil
        public var maxNodes: Int? = nil
        public var maxArrayCount: Int? = nil
        public var arrayOffsets: [String: Int]? = nil
        public var details: Set<ElementSnapshotRequest.Detail>? = nil
        public var includingAllAttributes = false
        public var checkingSettable: [String]? = nil
        public var xml: XML? = nil

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            var names = try fields.decodeIfPresent(Set<String>.self, forKey: .details)
            let includingAllAttributes = names?.remove(CodingKeys.allAttributes) != nil
            let details = try names.map { values in Set(try values.map { try ElementSnapshotRequest.Detail(rawValue: $0).required() }) }
            try self.init(
                attributes: fields.decode(forKey: .attributes), relationships: fields.decode(forKey: .relationships), excludedAttributes: fields.decode(forKey: .excludedAttributes),
                excludedRoles: fields.decode(forKey: .excludedRoles), maxDepth: fields.decode(forKey: .maxDepth), maxNodes: fields.decode(forKey: .maxNodes),
                maxArrayCount: fields.decode(forKey: .maxArrayCount), arrayOffsets: fields.decode(forKey: .arrayOffsets), details: details, includingAllAttributes: includingAllAttributes,
                checkingSettable: fields.decode(forKey: .checkingSettable), xml: fields.decode(forKey: .xml))
        }

        fileprivate func hierarchyRequest(for root: Root, policy: SessionPolicy) throws(AutomationError) -> Hierarchy<Element>.Request {
            let identity: [NSAccessibility.Attribute] = [.role, .subrole, .identifier, .title, .description]
            let defaults: (attributes: [NSAccessibility.Attribute], details: Set<ElementSnapshotRequest.Detail>) =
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
            let page = min(policy.limits.walk, maxArrayCount ?? InterfaceQuery.defaultLimit)
            let maximum = policy.limits.projectedAttributes
            let details = details ?? defaults.details
            let writable = checkingSettable?.map(NSAccessibility.Attribute.init(rawValue:)) ?? []
            let excluded = Set(excludedAttributes?.map(NSAccessibility.Attribute.init(rawValue:)) ?? [])
            let (navigation, boundary): ([NSAccessibility.Attribute], Int) =
                switch (relationships, depth) {
                case (let names?, _): (names.map(NSAccessibility.Attribute.init(rawValue:)), page)
                case (nil, 0): ([], 0)
                case (nil, _): ([.children], 0)
                }
            let links = navigation.filter { !excluded.contains($0) }
            let roles = Set(excludedRoles?.map(NSAccessibility.Role.init(rawValue:)) ?? [])
            let offsets = Dictionary(uniqueKeysWithValues: (arrayOffsets ?? [:]).map { (NSAccessibility.Attribute(rawValue: $0.key), $0.value) })
            let probes = contentProtectionAttributes.elements + (roles.isEmpty ? [] : [.role])
            let reserved = Set(probes).union(links)
            let invalid = AutomationError.invalidStep(field: .range, rules: [.invalidQueryBounds(maxProjectedAttributes: maximum)])
            let selected: [NSAccessibility.Attribute]? =
                switch attributes {
                case .some where includingAllAttributes: throw invalid
                case let names?: names.map(NSAccessibility.Attribute.init(rawValue:))
                case nil: includingAllAttributes ? nil : defaults.attributes
                }
            return switch (depth, limit, page, policy.limits.handles) {
            case (_, _, _, ...0): throw AutomationError(AccessibilityError.incomplete(.results))
            case _ where policy.limits.walk == 0: throw AutomationError(AccessibilityError.incomplete(.nodes))
            case (0..., 1..., 0..., _)
            where max(reserved.count, writable.count) <= maximum && offsets.values.allSatisfy({ $0 >= 0 }) && Set(links).isDisjoint(with: contentProtectionAttributes.elements + [.role]):
                .init(
                    element: .init(attributes: selected, details: details, checkingSettable: writable, excludingProtectedContent: true), requiredAttributes: probes, relationships: links,
                    excludingAttributes: excluded, excludingRoles: roles, arrayOffsets: offsets,
                    bounds: .init(depth: depth, nodes: min(policy.limits.walk, policy.limits.handles, limit), attributes: maximum - reserved.count, items: page, boundaryReferences: boundary),
                    timeout: policy.timing.messaging)
            default: throw invalid
            }
        }
    }
}

extension InterfaceQuery.Match {
    fileprivate func bindReferences(_ references: [Element: ElementReference], inspecting node: Hierarchy<Element>.Node) -> InterfaceQuery.Inspection.Result.Node? {
        references[target].map { reference in
            let origin = attributes.first { $0.name == .position }?.observation.value?.geometry.point
            let size = attributes.first { $0.name == .size }?.observation.value?.geometry.size
            let frame = origin.flatMap { point in size.map { CGRect(origin: point, size: $0) } }.flatMap { $0.isFiniteNonEmpty ? $0 : nil }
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
            var output = ""
            try AutomationError.catching {
                try graph.writeXML(
                    to: &output, content: selection.content, prettyPrinted: false, including: { references[$0] != nil },
                    includingField: { element, position in graph[element].map { !hidden.contains($0.fields[position].name) } == true })
            }
            return output
        }
        let nodes = zip(graph.nodes, projected).compactMap { node, match in match.bindReferences(references, inspecting: node) }
        let limits = OrderedSet(graph.limits).union(cuts)
        let result = InterfaceQuery.Inspection.Result(root: reference, nodes: nodes, unbound: identities.count - references.count, xml: xml)
        return .init(matches: [], visited: graph.visited, limits: limits.elements, inspection: result)
    }
}
