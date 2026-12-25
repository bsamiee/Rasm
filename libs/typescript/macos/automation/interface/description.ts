import { Array, Cause, Combiner, Effect, Equal, HashMap, Optic, Option, Predicate, Record, Schema, SchemaTransformation, Struct, UndefinedOr } from 'effect';
import { Action } from '#/action';
import { InterfaceElement } from '#/interface/element';
import { InterfaceTree } from '#/interface/tree';

// --- [VALUES] --------------------------------------------------------------------------

const TOOLBAR: typeof LocatorPath.Type = [['toolbar' satisfies (typeof Container.Type)['kind'], 'tool' satisfies keyof typeof Pointer.Type]];
const CHOICE = Array.append(TOOLBAR, ['choice' satisfies (typeof Control.Type)['kind'], 'tool'] as const);

// --- [TYPES] ---------------------------------------------------------------------------

type Tool = Omit<NonNullable<(typeof Control.Type)['options']>[number], 'locator'> & { readonly id: string };

const LocatorPath = Schema.Struct({ key: Schema.Struct({ identifier: Schema.Struct({ value: Schema.String }) }), role: Schema.String }).pipe(
    Schema.decodeTo(Schema.Tuple([Schema.String, Schema.String]), SchemaTransformation.transform({ decode: ({ role, key }) => [role, key.identifier.value] as const, encode: ([role, value]) => ({ key: { identifier: { value } }, role }) })),
    Schema.NonEmptyArray,
    Schema.fromJsonString,
);
const Control = InterfaceElement.cases.control.mapFields((fields) => ({
    ...Struct.omit(fields, ['_tag', 'ref', 'positional', 'alternate', 'disclosedBy', 'children']),
    locator: LocatorPath,
    opens: Schema.optionalKey(LocatorPath),
    options: InterfaceElement.cases.option.mapFields((stated) => ({ ...Struct.omit(stated, ['_tag', 'ref', 'children']), locator: LocatorPath })).pipe(Schema.Array, Schema.optionalKey),
}));
const Container = InterfaceElement.cases.container.mapFields((fields) => ({ ...Struct.pick(fields, ['kind', 'title']), locator: LocatorPath, parent: Schema.optionalKey(LocatorPath), controls: Schema.Array(Control) }));
const Pointer = InterfaceTree.Pointer.mapFields(Struct.omit(['cursor', 'draggingFrame']));
const Operation = Schema.TaggedUnion({
    pointer: { locator: LocatorPath, input: Action.PointerInput.check(Schema.makeFilter(({ button = 'left', by, edge, count = 1 }) => button === 'left' && by === undefined && edge === undefined && count === 1, { expected: 'left press or drag' })) },
    press: { locator: LocatorPath, to: Schema.optionalKey(InterfaceElement.Scalar) },
});
class InterfaceDescription extends Schema.Opaque<InterfaceDescription>()(
    Schema.Struct({ containers: Schema.Array(Container), pointer: Schema.optionalKey(Pointer) }).check(
        Schema.makeFilter(
            ({ containers }) => {
                const held = locators(containers);
                return Array.dedupe(held).length === held.length;
            },
            { expected: 'one locator per container, control, and option' },
        ),
        Schema.makeFilter(
            ({ containers }) => {
                const positions = HashMap.fromIterable(containers.map(({ locator }, at) => [locator, at] as const));
                return !containers.some(({ parent }, at) => parent !== undefined && Option.exists(positions.pipe(HashMap.get(parent)), (owner) => owner >= at));
            },
            { expected: 'each container after its parent' },
        ),
    ),
) {
    static readonly LocatorPath = LocatorPath;
    static readonly Operation = Operation;
    static readonly Container = Container;
    static readonly Control = Control;
    static readonly Pointer = Pointer;
    static readonly Toolbar = { root: TOOLBAR, choice: CHOICE, canvas: Array.append(TOOLBAR, ['region' satisfies (typeof Control.Type)['kind'], 'canvas'] as const), tool: (id: string) => Array.append(TOOLBAR, ['tool', id] as const) };
    static readonly concat = (descriptions: readonly InterfaceDescription[]): InterfaceDescription => InterfaceDescription.make({ containers: descriptions.flatMap(({ containers }) => containers), ...UndefinedOr.map(overlay.combineAll(descriptions.map(({ pointer }) => pointer)), (pointer) => ({ pointer })) });

    static readonly applyTools = (described: InterfaceDescription, { tools, toolbar = [] }: { readonly tools: HashMap.HashMap<string, Partial<Omit<Tool, 'id'>>>; readonly toolbar?: readonly (readonly string[])[] }): InterfaceDescription =>
        Option.match(Array.head(Array.flatten(Optic.getAll(choices)(described))), {
            onNone: () => described,
            onSome: ({ options = [], value }) => {
                const held = new Map(Array.map(options, (option) => [Array.lastNonEmpty(option.locator)[1], option] as const));
                const complete = (id: string, stated: Partial<Omit<Tool, 'id'>> = {}) => {
                    const declared = tools.pipe(HashMap.get(id), Option.getOrUndefined);
                    return { ...declared, ...stated, label: [stated.label, declared?.label].find((label) => label !== undefined && label !== id) ?? id };
                };
                const text = value?._tag === 'text' ? value.value : undefined;
                const current = Option.getOrUndefined(Array.findFirst(held, ([, option]) => option.label === text));
                const declared = Array.map(Array.dedupe([...held.keys(), ...toolbar.flat()]), (id) => ({ ...complete(id, held.get(id)), locator: InterfaceDescription.Toolbar.tool(id) }));
                const choice = { ...UndefinedOr.map(current, ([id, option]) => ({ value: { _tag: 'text' as const, value: complete(id, option).label } })), ...Array.match(declared, { onEmpty: () => ({}), onNonEmpty: (known) => ({ options: known }) }) };
                const read: typeof Pointer.Type = described.pointer ?? {};
                return InterfaceDescription.make({
                    ...choices.modifyAll(Array.map((control) => ({ ...control, ...choice })))(described),
                    ...UndefinedOr.map(current?.[0] ?? text, (id) => ({ pointer: { ...read, ...Struct.renameKeys(complete(id, Struct.renameKeys(Struct.pick(read, ['tool', 'shortcut', 'help']), { tool: 'label' })), { label: 'tool' }) } })),
                });
            },
        });
    static readonly compose = Effect.fnUntraced(function* <E, R>(tree: InterfaceTree, { containers, pointer }: InterfaceDescription, intern: (locators: readonly (typeof InterfaceElement.Locator.Type)[]) => Effect.Effect<readonly (typeof InterfaceElement.Ref.Type)[], E, R>) {
        const paths = Array.dedupe([...locators(containers), ...Array.flatMapNullishOr(containers, Struct.get('parent')), ...Array.flatMapNullishOr(Array.flatMap(containers, Struct.get('controls')), Struct.get('opens'))]);
        const texts = paths.map((path) => encodePath(path));
        const refs = yield* intern(texts).pipe(
            Effect.filterOrFail(
                (held) => held.length === paths.length,
                (held) => new Cause.NoSuchElementError(`intern returned ${held.length} references for ${paths.length} locators`),
            ),
        );
        const interned = HashMap.fromIterable(Array.zipWith(paths, Array.zip(texts, refs), (path, [locator, ref]) => [path, { locator, ref }] as const));
        const at = (path: typeof LocatorPath.Type) => HashMap.getUnsafe(interned, path);
        const native = InterfaceTree.flatten(tree.elements);
        const matches = Record.values(Record.intersection(singles(containers.filter(({ parent }) => parent === undefined)), singles(native), ([stated], [held]) => ({ stated, held })));
        const replaced = new Map(matches.map(({ stated, held }) => [held.ref, stated]));
        const successors = new Map<typeof InterfaceElement.Ref.Type | undefined, typeof InterfaceElement.Ref.Type>(matches.map(({ stated, held }) => [held.ref, at(stated.locator).ref]));
        const place = ({ locator, parent, controls, ...stated }: typeof Container.Type, held?: (typeof native)[number]) => ({
            ...InterfaceElement.cases.container.make({ ...at(locator), ...stated }),
            ...UndefinedOr.map(held, Struct.pick(['window', 'frame', 'layer', 'focused', 'modal', 'prompting'])),
            parent: successors.get(held?.parent) ?? held?.parent ?? UndefinedOr.map(parent, (path) => at(path).ref),
            children: controls.map(({ locator: control, opens, options = [], ...facts }) =>
                InterfaceElement.cases.control.make({ ...facts, ...at(control), ...UndefinedOr.map(opens, (opened) => ({ opens: at(opened).ref })), children: options.map(({ locator: option, ...listed }) => InterfaceElement.cases.option.make({ ...listed, ref: at(option).ref })) }),
            ),
        });
        const kept = native.map((held) => UndefinedOr.match(replaced.get(held.ref), { onUndefined: () => ({ ...held, parent: successors.get(held.parent) ?? held.parent }), onDefined: (stated) => place(stated, held) }));
        const added = Array.difference(containers, [...replaced.values()]).map((stated) => place(stated));
        return { model: { ...tree, elements: InterfaceTree.nest([...kept, ...added]), ...UndefinedOr.map(overlay.combine(tree.pointer, pointer), (merged) => ({ pointer: merged })) } satisfies InterfaceTree, sourcePaths: HashMap.fromIterable(Array.zip(refs, paths)) };
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodePath = Schema.encodeSync(LocatorPath);

const choices = Optic.id<InterfaceDescription>()
    .key('containers')
    .forEach((container) => container.key('controls').forEach((control) => control.check(Schema.makeFilter(({ locator }) => Equal.equals(locator, CHOICE)))));
const overlay = UndefinedOr.makeReducer(Combiner.make<typeof InterfaceTree.Pointer.Type>((under, over) => ({ ...(over.tool === undefined ? under : Struct.omit(under, ['tool', 'shortcut', 'help'])), ...over })));
const singles = <A extends { readonly kind: string }>(held: readonly A[]) =>
    Record.filter(
        Array.groupBy(held, ({ kind }): string => kind),
        Predicate.isTupleOf(1),
    );
const locators = (containers: readonly (typeof Container.Type)[]): readonly (typeof LocatorPath.Type)[] => Array.flatMap(containers, ({ locator, controls }) => [locator, ...Array.flatMap(controls, ({ locator: control, options = [] }) => [control, ...Array.map(options, Struct.get('locator'))])]);

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceDescription };
