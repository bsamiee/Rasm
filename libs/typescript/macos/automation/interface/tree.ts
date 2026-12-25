import { Schema } from 'effect';
import { InterfaceElement } from '#/interface/element';
import { Shortcut } from '#/interface/shortcut';

// --- [TYPES] ---------------------------------------------------------------------------

const Pointer = Schema.Struct({
    tool: Schema.optionalKey(Schema.String),
    shortcut: Schema.optionalKey(Shortcut),
    help: Schema.optionalKey(Schema.String),
    holding: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    operations: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    cursor: Schema.optionalKey(Schema.TaggedUnion({ system: { name: Schema.String }, custom: { digest: Schema.String, hotSpot: InterfaceElement.Point, size: InterfaceElement.Point } })),
    draggingFrame: Schema.optionalKey(InterfaceElement.Frame),
});
class InterfaceTree extends Schema.Opaque<InterfaceTree>()(Schema.Struct({ sequence: Schema.Int, elements: InterfaceElement.cases.container.fields.children, pointer: Schema.optionalKey(Pointer) })) {
    static readonly Pointer = Pointer;
    static readonly Scope = Schema.TaggedUnion({ application: {}, container: { ref: InterfaceElement.Ref }, menu: { ref: InterfaceElement.Ref }, rows: { ref: InterfaceElement.Ref, from: Schema.Natural, count: Schema.Int.check(Schema.isGreaterThan(0)) }, text: { ref: InterfaceElement.Ref }, menus: {} });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceTree };
