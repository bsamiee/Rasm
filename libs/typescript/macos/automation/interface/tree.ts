import { Schema } from 'effect';
import { Element } from '#/interface/element';
import { Shortcut } from '#/interface/shortcut';

// --- [TYPES] ---------------------------------------------------------------------------

const Pointer = Schema.Struct({
    tool: Schema.optionalKey(Schema.String),
    shortcut: Schema.optionalKey(Shortcut),
    help: Schema.optionalKey(Schema.String),
    holding: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    operations: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    cursor: Schema.optionalKey(Schema.TaggedUnion({ system: { name: Schema.String }, custom: { digest: Schema.String, hotSpot: Element.Point, size: Element.Point } })),
    draggingFrame: Schema.optionalKey(Element.Frame),
});
class InterfaceTree extends Schema.Opaque<InterfaceTree>()(Schema.Struct({ sequence: Schema.Int, elements: Element.cases.container.fields.children, pointer: Schema.optionalKey(Pointer) })) {
    static readonly Pointer = Pointer;
    static readonly Scope = Schema.TaggedUnion({ application: {}, container: { ref: Element.Ref }, menu: { ref: Element.Ref }, rows: { ref: Element.Ref, from: Schema.Natural, count: Schema.Int.check(Schema.isGreaterThan(0)) }, text: { ref: Element.Ref }, menus: {} });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceTree };
