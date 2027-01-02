import { Schema, Struct } from 'effect';
import { AutomationError } from '#/errors';
import { InterfaceElement } from '#/interface/element';

// --- [VALUES] --------------------------------------------------------------------------

const elementDetails = ['attributeNames', 'actions', 'actionDescriptions', 'parameterizedAttributes'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const ElementReference = Schema.Struct({ session: Schema.String.check(Schema.isUUID()), slot: Schema.Natural });
const Target = Schema.Union([InterfaceElement.Ref, ElementReference]);
const arrayPage = { maxArrayCount: Schema.optionalKey(Schema.Natural), arrayOffsets: Schema.optionalKey(Schema.Record(Schema.String, Schema.Natural)) };
const checkingSettable = Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'AX names to check for writability without changing their values.' });

const parameters = Schema.TaggedUnion({ scalar: { value: InterfaceElement.Scalar }, ...InterfaceElement.textMarkers, element: { ref: Target } });
type Parameter = typeof parameters.Type | { readonly _tag: 'list'; readonly values: readonly Parameter[] };
const Parameter: Schema.Codec<Parameter> = Schema.Union([parameters, Schema.TaggedStruct('list', { values: Schema.Array(Schema.suspend((): Schema.Codec<Parameter> => Parameter)) })]);

const Parameterized = Schema.TaggedUnion({
    attribute: { name: Schema.String, parameter: Parameter },
    ...Struct.Record(['stringForRange', 'boundsForRange', 'attributedStringForRange', 'rtfForRange'], { start: Schema.Natural.annotate({ description: 'Starting UTF-16 offset.' }), end: Schema.Natural.annotate({ description: 'Exclusive ending UTF-16 offset.' }) }),
    ...Struct.Record(['lineForIndex', 'rangeForIndex', 'styleRangeForIndex'], { index: Schema.Natural.annotate({ description: 'Zero-based UTF-16 offset.' }) }),
    rangeForLine: { line: Schema.Natural.annotate({ description: 'Zero-based line number.' }) },
    ...Struct.Record(['rangeForPosition', 'layoutPointForScreenPoint'], { at: InterfaceElement.Point }),
    screenPointForLayoutPoint: { point: InterfaceElement.Point.annotate({ description: 'Point in the element’s layout coordinates.' }) },
    ...Struct.Record(['layoutSizeForScreenSize', 'screenSizeForLayoutSize'], { size: InterfaceElement.Point.annotate({ description: '[width, height] in the source coordinate system.' }) }),
    cellForColumnAndRow: Struct.Record(['column', 'row'], Schema.Natural),
    ...Struct.Record(['indexForChild', 'indexForChildInNavigationOrder'], { child: ElementReference }),
    convertRelativeFrame: { frame: InterfaceElement.Frame.annotate({ description: 'Relative rectangle as [[x, y], [width, height]] in the source element’s coordinates.' }) },
}).check(Schema.makeFilter((read) => !('start' in read) || read.start <= read.end || 'end must be at or after start'));

const Inspection = Schema.Struct({
    ...Struct.Record(['attributes', 'relationships', 'excludedAttributes', 'excludedRoles'], Schema.String.pipe(Schema.Array, Schema.optionalKey)),
    xml: Schema.optionalKey(Schema.Literals(['metadata', 'unprotected'])),
    maxNodes: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
    maxDepth: Schema.optionalKey(Schema.Natural),
    ...arrayPage,
    checkingSettable,
    details: Schema.Literals(['allAttributes', ...elementDetails]).pipe(Schema.Array, Schema.optionalKey),
}).check(Schema.makeFilter(({ attributes, details }) => attributes === undefined || details?.includes('allAttributes') !== true || 'allAttributes requires omitting attributes'));

const ElementAction = Schema.Struct({ identifier: Schema.String, description: Schema.NullOr(Schema.String).pipe(AutomationError.Result, Schema.optionalKey) });
const Observation = Schema.TaggedUnion({ value: { value: InterfaceElement.attributeValue(ElementReference) }, refused: { code: Schema.Int }, unanswered: {}, malformed: {}, protected: {}, null: {}, missing: {} });

const Attribute = Schema.Struct({
    name: Schema.String,
    observation: Observation,
    ...Struct.Record(['count', 'offset', 'nextOffset'], Schema.optionalKey(Schema.Natural)),
    ...Struct.Record(['error', 'countError'], Schema.optionalKey(AutomationError.Json)),
    referenceErrors: Schema.optionalKey(Schema.Record(Schema.String, AutomationError.Json)),
    truncated: Schema.optionalKey(Schema.Boolean),
});

const nodeFields = {
    reference: ElementReference,
    attributes: Schema.Array(Attribute),
    ...Struct.Record(['attributeNames', 'parameterizedAttributes'], Schema.Array(Schema.String).pipe(AutomationError.Result, Schema.optionalKey)),
    actions: Schema.Array(ElementAction).pipe(AutomationError.Result, Schema.optionalKey),
    writability: Schema.Record(Schema.String, AutomationError.Result(Schema.Boolean)).pipe(Schema.optionalKey),
};

const Limits = Schema.Array(Schema.Literals(['nodes', 'depth', 'results', 'unavailable', 'edges', 'array', 'attributes', 'deadline']));

const InspectionResult = Schema.Struct({
    root: ElementReference,
    xml: Schema.optionalKey(Schema.String),
    unbound: Schema.Natural,
    nodes: Schema.Array(Schema.Struct({ ...nodeFields, depth: Schema.Natural, source: Schema.Literals(['element', 'bulk', 'recovered']), frame: Schema.optionalKey(InterfaceElement.Frame), edges: Schema.Array(Attribute), limits: Limits, error: Schema.optionalKey(AutomationError.Json) })),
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
        matching: Schema.optionalKey(Schema.Struct({ ...Struct.Record(['role', 'subrole', 'identifier', 'label'], Schema.optionalKey(Schema.String)), value: Schema.optionalKey(InterfaceElement.Scalar), attributes: Schema.optionalKey(Schema.Record(Schema.String, InterfaceElement.Scalar)) })),
        attributes: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        ...arrayPage,
        checkingSettable,
        details: Schema.Literals(elementDetails).pipe(Schema.Array, Schema.optionalKey),
        offset: Schema.optionalKey(Schema.Natural),
        limit: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
        inspection: Schema.optionalKey(Inspection),
        parameterized: Schema.optionalKey(Parameterized),
    }).check(
        Schema.makeFilter((query) => query.inspection === undefined || Struct.keys(query).every((field) => field === 'inspection' || field === 'root') || 'inspection takes only a root'),
        Schema.makeFilter((query) => query.parameterized === undefined || Struct.keys(query).every((field) => field === 'parameterized' || field === 'root') || 'parameterized reads take only a root'),
    ),
) {
    static readonly ElementReference = ElementReference;
    static readonly Parameterized = Parameterized;
    static readonly Target = Target;
    static readonly Results = Schema.Struct({ matches: Schema.Array(Schema.Struct(nodeFields)), visited: Schema.Natural, limits: Limits, inspection: Schema.optionalKey(InspectionResult), parameterized: Schema.optionalKey(Schema.Struct({ reference: ElementReference, observation: Observation })) });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceQuery };
