import { Schema } from 'effect';
import { InterfaceElement } from '#/interface/element';

// --- [TYPES] ---------------------------------------------------------------------------

const ElementReference = Schema.Struct({ session: Schema.String.check(Schema.isUUID()), slot: Schema.Natural });
class InterfaceQuery extends Schema.Opaque<InterfaceQuery>()(
    Schema.Struct({
        root: Schema.optionalKey(Schema.TaggedUnion({ application: {}, window: { id: InterfaceElement.WindowNumber }, focused: {}, point: { at: InterfaceElement.Point, window: Schema.optionalKey(InterfaceElement.WindowNumber) }, element: { ref: ElementReference } })),
        candidates: Schema.optionalKey(
            Schema.TaggedUnion({
                root: {},
                children: {},
                descendants: { depth: Schema.optionalKey(Schema.Natural), order: Schema.optionalKey(Schema.Literals(['breadthFirst', 'depthFirst'])) },
                search: { keys: Schema.String.pipe(Schema.Array, Schema.optionalKey), visibleOnly: Schema.optionalKey(Schema.Boolean) },
            }),
        ),
        matching: Schema.optionalKey(Schema.Struct({ role: Schema.optionalKey(Schema.String), identifier: Schema.optionalKey(Schema.String), label: Schema.optionalKey(Schema.String), value: Schema.optionalKey(InterfaceElement.Scalar) })),
        attributes: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        offset: Schema.optionalKey(Schema.Natural),
        limit: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
    }),
) {
    static readonly ElementReference = ElementReference;
    static readonly ElementAction = Schema.Struct({ identifier: Schema.String, label: Schema.optionalKey(Schema.String) });
    static readonly Results = Schema.Struct({
        matches: Schema.Array(Schema.Struct({ reference: ElementReference, attributes: Schema.Array(Schema.Struct({ name: Schema.String, observation: Schema.TaggedUnion({ value: { value: InterfaceElement.attributeValue(ElementReference) }, refused: { code: Schema.Int }, unanswered: {}, malformed: {}, protected: {} }) })) })),
        visited: Schema.Natural,
        limits: Schema.Array(Schema.Literals(['nodes', 'depth', 'results', 'unavailable'])),
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceQuery };
