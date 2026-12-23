import { Schema } from 'effect';
import { Element } from '#/interface/element';

// --- [TYPES] ---------------------------------------------------------------------------

const Reference = Schema.Struct({ session: Schema.String.check(Schema.isUUID()), slot: Schema.Natural });
const Root = Schema.TaggedUnion({ application: {}, window: { id: Element.WindowNumber }, focused: {}, point: { at: Element.Point, window: Schema.optionalKey(Element.WindowNumber) }, element: { ref: Reference } });
const Observation = Schema.TaggedUnion({ value: { value: Element.AttributeValue }, refused: { code: Schema.Int }, unanswered: {}, malformed: {}, protected: {} });
const Match = Schema.Struct({ reference: Reference, attributes: Schema.Array(Schema.Struct({ name: Schema.String, observation: Observation })) });
const Results = Schema.Struct({ matches: Schema.Array(Match), visited: Schema.Natural, limits: Schema.Array(Schema.Literals(['nodes', 'depth', 'results', 'unavailable'])) });
const Action = Schema.Struct({ identifier: Schema.String, label: Schema.optionalKey(Schema.String) });
const InterfaceQuery = Object.assign(
    Schema.Struct({
        root: Schema.optionalKey(Root),
        relation: Schema.optionalKey(Schema.Literals(['root', 'children', 'descendants'])),
        order: Schema.optionalKey(Schema.Literals(['breadthFirst', 'depthFirst', 'native'])),
        matching: Schema.optionalKey(Schema.Struct({ role: Schema.optionalKey(Schema.String), identifier: Schema.optionalKey(Schema.String), label: Schema.optionalKey(Schema.String), value: Schema.optionalKey(Schema.Union([Element.Value, Element.Frame])) })),
        attributes: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        offset: Schema.optionalKey(Schema.Natural),
        limit: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
        depth: Schema.optionalKey(Schema.Natural),
    }),
    { Reference, Root, Results, Action },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceQuery };
