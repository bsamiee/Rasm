import { Array, Function, Predicate, Schema, Struct } from 'effect';
import { InterfaceElement } from '#/interface/element';
import { Shortcut } from '#/interface/shortcut';

// --- [TYPES] ---------------------------------------------------------------------------

type Container = typeof InterfaceElement.cases.container.Type;
type Placed = Container & { readonly parent: Container['ref'] | undefined };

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

    static readonly flatten = (elements: readonly InterfaceElement[], parent?: Placed['parent']): readonly Placed[] =>
        elements.filter(isContainer).flatMap(({ children, ...container }) => [{ ...container, parent, children: children.filter(Predicate.not(isContainer)) }, ...InterfaceTree.flatten(children, container.ref)]);

    static readonly nest = Function.memoize((containers: readonly Placed[]): InterfaceTree['elements'] => {
        const refs = new Set(containers.map(Struct.get('ref')));
        const inner = Map.groupBy(containers, ({ parent }) => (parent !== undefined && refs.has(parent) ? parent : undefined));
        const beneath = (parentRef?: Placed['parent']): readonly Container[] => Array.map(inner.get(parentRef) ?? [], ({ parent: _, ...container }) => ({ ...container, children: [...container.children, ...beneath(container.ref)] }));
        return beneath();
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isContainer = InterfaceElement.isAnyOf(['container']);

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceTree };
