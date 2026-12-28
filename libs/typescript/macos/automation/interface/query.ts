import { Schema, Struct } from 'effect';
import { AutomationError } from '#/errors';
import { InterfaceElement } from '#/interface/element';

// --- [TYPES] ---------------------------------------------------------------------------

const ElementReference = Schema.Struct({ session: Schema.String.check(Schema.isUUID()), slot: Schema.Natural });
const Target = Schema.Union([InterfaceElement.Ref, ElementReference]);
const ElementAction = Schema.Struct({ identifier: Schema.String, description: Schema.NullOr(Schema.String).pipe(AutomationError.Result, Schema.optionalKey) });
const arrayPage = { maxArrayCount: Schema.optionalKey(Schema.Natural), arrayOffsets: Schema.optionalKey(Schema.Record(Schema.String, Schema.Natural)) };
const Inspection = Schema.Struct({
    ...Struct.Record(['attributes', 'relationships', 'excludedAttributes', 'excludedRoles'], Schema.String.pipe(Schema.Array, Schema.optionalKey)),
    xml: Schema.optionalKey(Schema.Literals(['metadata', 'unprotected'])),
    maxNodes: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
    maxDepth: Schema.optionalKey(Schema.Natural),
    ...arrayPage,
    details: Schema.Literals(['allAttributes', 'actions', 'actionDescriptions', 'parameterizedAttributes']).pipe(Schema.Array, Schema.optionalKey),
}).check(Schema.makeFilter(({ attributes, details }) => attributes === undefined || details?.includes('allAttributes') !== true || 'allAttributes requires omitting attributes'));
const Attribute = Schema.Struct({
    name: Schema.String,
    observation: Schema.TaggedUnion({ value: { value: InterfaceElement.attributeValue(ElementReference) }, refused: { code: Schema.Int }, unanswered: {}, malformed: {}, protected: {}, null: {}, missing: {} }),
    ...Struct.Record(['count', 'offset'], Schema.optionalKey(Schema.Natural)),
});
const nodeFields = { reference: ElementReference, attributes: Schema.Array(Attribute) };
const Limits = Schema.Array(Schema.Literals(['nodes', 'depth', 'results', 'unavailable', 'edges', 'array', 'attributes', 'deadline']));
const InspectionResult = Schema.Struct({
    root: ElementReference,
    xml: Schema.optionalKey(Schema.String),
    unbound: Schema.Natural,
    nodes: Schema.Array(
        Schema.Struct({
            ...nodeFields,
            depth: Schema.Natural,
            source: Schema.Literals(['element', 'bulk', 'recovered']),
            frame: Schema.optionalKey(InterfaceElement.Frame),
            edges: Schema.Array(Attribute),
            actions: Schema.Array(ElementAction).pipe(AutomationError.Result, Schema.optionalKey),
            parameterizedAttributes: Schema.Array(Schema.String).pipe(AutomationError.Result, Schema.optionalKey),
            limits: Limits,
            error: Schema.optionalKey(AutomationError.Json),
        }),
    ),
});

class InterfaceQuery extends Schema.Opaque<InterfaceQuery>()(
    Schema.Struct({
        root: Schema.optionalKey(Schema.TaggedUnion({ application: {}, window: { id: InterfaceElement.WindowNumber }, focused: {}, point: { at: InterfaceElement.Point, window: Schema.optionalKey(InterfaceElement.WindowNumber) }, element: { ref: Target } })),
        candidates: Schema.optionalKey(
            Schema.TaggedUnion({
                root: {},
                children: {},
                descendants: { depth: Schema.optionalKey(Schema.Natural), order: Schema.optionalKey(Schema.Literals(['breadthFirst', 'depthFirst'])) },
                search: {
                    keys: Schema.String.pipe(Schema.Array, Schema.optionalKey),
                    direction: Schema.optionalKey(Schema.Literals(['next', 'previous'])),
                    start: Schema.optionalKey(Target),
                    text: Schema.optionalKey(Schema.String),
                    visibleOnly: Schema.optionalKey(Schema.Boolean),
                    immediateDescendantsOnly: Schema.optionalKey(Schema.Boolean),
                },
            }),
        ),
        matching: Schema.optionalKey(Schema.Struct({ role: Schema.optionalKey(Schema.String), identifier: Schema.optionalKey(Schema.String), label: Schema.optionalKey(Schema.String), value: Schema.optionalKey(InterfaceElement.Scalar) })),
        attributes: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        ...arrayPage,
        offset: Schema.optionalKey(Schema.Natural),
        limit: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
        inspection: Schema.optionalKey(Inspection),
    }).check(Schema.makeFilter((query) => query.inspection === undefined || Struct.keys(query).every((field) => field === 'inspection' || field === 'root') || 'inspection takes only a root')),
) {
    static readonly ElementReference = ElementReference;
    static readonly Target = Target;
    static readonly Results = Schema.Struct({ matches: Schema.Array(Schema.Struct(nodeFields)), visited: Schema.Natural, limits: Limits, inspection: Schema.optionalKey(InspectionResult) });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceQuery };
