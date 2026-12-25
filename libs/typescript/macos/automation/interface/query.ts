import { Schema } from 'effect';
import { Element } from '#/interface/element';

// --- [TYPES] ---------------------------------------------------------------------------

const Reference = Schema.Struct({ session: Schema.String.check(Schema.isUUID()), slot: Schema.Natural });
class InterfaceQuery extends Schema.Opaque<InterfaceQuery>()(
    Schema.Struct({
        root: Schema.optionalKey(Schema.TaggedUnion({ application: {}, window: { id: Element.WindowNumber }, focused: {}, point: { at: Element.Point, window: Schema.optionalKey(Element.WindowNumber) }, element: { ref: Reference } })),
        relation: Schema.optionalKey(Schema.Literals(['root', 'children', 'descendants'])),
        order: Schema.optionalKey(Schema.Literals(['breadthFirst', 'depthFirst', 'native'])),
        matching: Schema.optionalKey(Schema.Struct({ role: Schema.optionalKey(Schema.String), identifier: Schema.optionalKey(Schema.String), label: Schema.optionalKey(Schema.String), value: Schema.optionalKey(Element.Value) })),
        attributes: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        offset: Schema.optionalKey(Schema.Natural),
        limit: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
        depth: Schema.optionalKey(Schema.Natural),
    }),
) {
    static readonly Reference = Reference;
    static readonly Action = Schema.Struct({ identifier: Schema.String, label: Schema.optionalKey(Schema.String) });
    static readonly Results = Schema.Struct({
        matches: Schema.Array(Schema.Struct({ reference: Reference, attributes: Schema.Array(Schema.Struct({ name: Schema.String, observation: Schema.TaggedUnion({ value: { value: Element.AttributeValue }, refused: { code: Schema.Int }, unanswered: {}, malformed: {}, protected: {} }) })) })),
        visited: Schema.Natural,
        limits: Schema.Array(Schema.Literals(['nodes', 'depth', 'results', 'unavailable'])),
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceQuery };
