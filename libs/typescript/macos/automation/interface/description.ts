import { Array, Cause, Combiner, Effect, Equal, HashMap, Optic, Option, Predicate, Record, Schema, SchemaTransformation, Struct, UndefinedOr } from 'effect';
import { Action } from '#/action';
import { InterfaceElement } from '#/interface/element';
import { InterfaceTree } from '#/interface/tree';

// --- [VALUES] --------------------------------------------------------------------------

const TOOLBAR: typeof LocatorPath.Type = [['toolbar' satisfies (typeof Container.Type)['kind'], 'tool' satisfies keyof typeof Pointer.Type]];
const CHOICE = Array.append(TOOLBAR, ['choice' satisfies (typeof Control.Type)['kind'], 'tool'] as const);

// --- [TYPES] ---------------------------------------------------------------------------

type Locator = typeof InterfaceElement.Locator.Type;
type Ref = typeof InterfaceElement.Ref.Type;

const LocatorPath = Schema.Struct({ key: Schema.Struct({ identifier: Schema.Struct({ value: Schema.String }) }), role: Schema.String }).pipe(
    Schema.decodeTo(Schema.Tuple([Schema.String, Schema.String]), SchemaTransformation.transform({ decode: ({ role, key }) => [role, key.identifier.value] as const, encode: ([role, value]) => ({ key: { identifier: { value } }, role }) })),
    Schema.NonEmptyArray,
    Schema.fromJsonString,
);
const Control = InterfaceElement.cases.control.mapFields((fields) => ({
    ...Struct.omit(fields, ['_tag', 'ref', 'positional', 'alternate', 'disclosedBy', 'children']),
    locator: LocatorPath,
    opens: Schema.optionalKey(LocatorPath),
    options: InterfaceElement.cases.option.mapFields((option) => ({ ...Struct.omit(option, ['_tag', 'ref', 'children']), locator: LocatorPath })).pipe(Schema.Array, Schema.optionalKey),
}));
const Container = InterfaceElement.cases.container.mapFields((fields) => ({ ...Struct.pick(fields, ['kind', 'title']), locator: LocatorPath, parent: Schema.optionalKey(LocatorPath), controls: Schema.Array(Control) }));
const Pointer = InterfaceTree.Pointer.mapFields(Struct.omit(['cursor', 'draggingFrame']));
const Tools = Schema.Struct({
    tools: Schema.HashMap(
        Schema.String,
        InterfaceElement.cases.option.mapFields(({ label, help, shortcut }) => ({ label: Schema.optionalKey(label), help, shortcut })),
    ),
    toolbar: Schema.String.pipe(Schema.Array, Schema.Array, Schema.optionalKey),
});
const Operation = Schema.TaggedUnion({
    pointer: { locator: LocatorPath, input: Action.PointerInput.check(Schema.makeFilter(({ button = 'left', by, edge, count = 1 }) => button === 'left' && by === undefined && edge === undefined && count === 1, { expected: 'left press or drag' })) },
    press: { locator: LocatorPath, to: Schema.optionalKey(InterfaceElement.Scalar) },
});
class InterfaceDescription extends Schema.Opaque<InterfaceDescription>()(
    Schema.Struct({ containers: Schema.Array(Container), pointer: Schema.optionalKey(Pointer) }).check(
        Schema.makeFilter(
            ({ containers }) => {
                const locatorList = locators(containers);
                return Array.dedupe(locatorList).length === locatorList.length;
            },
            { expected: 'one locator per container, control, and option' },
        ),
        Schema.makeFilter(
            ({ containers }) => {
                const positions = HashMap.fromIterable(containers.map(({ locator }, index) => [locator, index] as const));
                return !containers.some(({ parent }, index) => parent !== undefined && Option.exists(positions.pipe(HashMap.get(parent)), (owner) => owner >= index));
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
    static readonly Tools = Tools;
    static readonly Toolbar = { root: TOOLBAR, choice: CHOICE, canvas: Array.append(TOOLBAR, ['region' satisfies (typeof Control.Type)['kind'], 'canvas'] as const), tool: (id: string) => Array.append(TOOLBAR, ['tool', id] as const) };
    static readonly concat = (descriptions: readonly InterfaceDescription[]): InterfaceDescription => InterfaceDescription.make({ containers: descriptions.flatMap(({ containers }) => containers), ...UndefinedOr.map(pointerReducer.combineAll(descriptions.map(({ pointer }) => pointer)), (pointer) => ({ pointer })) });

    static readonly applyTools = (described: InterfaceDescription, { tools, toolbar = [] }: typeof Tools.Type): InterfaceDescription =>
        Option.match(Array.head(Array.flatten(Optic.getAll(choices)(described))), {
            onNone: () => described,
            onSome: ({ options = [], value }) => {
                const optionsById = new Map(Array.map(options, (option) => [Array.lastNonEmpty(option.locator)[1], option] as const));
                const withDeclared = (id: string, read: Partial<Omit<NonNullable<(typeof Control.Type)['options']>[number], 'locator'>> = {}) => {
                    const declared = tools.pipe(HashMap.get(id), Option.getOrUndefined);
                    return { ...declared, ...read, label: [read.label, declared?.label].find((label) => label !== undefined && label !== id) ?? id };
                };
                const text = Option.getOrUndefined(InterfaceElement.textOf(value));
                const current = Option.getOrUndefined(Array.findFirst(optionsById, ([, option]) => option.label === text));
                const allTools = Array.map(Array.dedupe([...optionsById.keys(), ...toolbar.flat()]), (id) => ({ ...withDeclared(id, optionsById.get(id)), locator: InterfaceDescription.Toolbar.tool(id) }));
                const choice = { ...UndefinedOr.map(current, ([id, option]) => ({ value: { _tag: 'text' as const, value: withDeclared(id, option).label } })), ...(Array.isReadonlyArrayNonEmpty(allTools) && { options: allTools }) };
                const pointer: typeof Pointer.Type = described.pointer ?? {};
                return InterfaceDescription.make({
                    ...choices.modifyAll(Array.map((control) => ({ ...control, ...choice })))(described),
                    ...UndefinedOr.map(current?.[0] ?? text, (id) => ({ pointer: { ...pointer, ...Struct.renameKeys(withDeclared(id, Struct.renameKeys(Struct.pick(pointer, ['tool', 'shortcut', 'help']), { tool: 'label' })), { label: 'tool' }) } })),
                });
            },
        });
    static readonly compose = Effect.fnUntraced(function* <E, R>(tree: InterfaceTree, { containers, pointer }: InterfaceDescription, intern: (locators: readonly Locator[]) => Effect.Effect<HashMap.HashMap<Locator, Ref>, E, R>) {
        const paths = Array.dedupe([...locators(containers), ...Array.flatMapNullishOr(containers, Struct.get('parent')), ...Array.flatMapNullishOr(Array.flatMap(containers, Struct.get('controls')), Struct.get('opens'))]);
        const encoded = Array.map(paths, (path) => [path, encodePath(path)] as const);
        const refs = yield* intern(Array.map(encoded, ([, locator]) => locator));
        const missing = Array.filter(encoded, ([, locator]) => !HashMap.has(refs, locator));
        yield* Array.isReadonlyArrayEmpty(missing) ? Effect.void : new Cause.NoSuchElementError(`no reference for ${Array.map(missing, ([, locator]) => locator).join(', ')}`);
        const interned = HashMap.fromIterable(Array.map(encoded, ([path, locator]) => [path, { locator, ref: HashMap.getUnsafe(refs, locator) }] as const));
        const lookUp = (path: typeof LocatorPath.Type) => HashMap.getUnsafe(interned, path);

        // --- [CONTAINERS]

        const native = InterfaceTree.flatten(tree.elements);
        const matches = Record.intersection(soleOfKind(containers.filter(({ parent }) => parent === undefined)), soleOfKind(native), ([described], [original]) => [original.ref, described] as const);
        const replacements = new Map<Ref | undefined, typeof Container.Type>(Record.values(matches));
        const currentRef = (ref: Ref | undefined) => UndefinedOr.match(replacements.get(ref), { onUndefined: () => ref, onDefined: ({ locator }) => lookUp(locator).ref });
        const toContainer = ({ locator, parent, controls, ...container }: typeof Container.Type, original?: (typeof native)[number]) => ({
            ...InterfaceElement.cases.container.make({ ...lookUp(locator), ...container }),
            ...UndefinedOr.map(original, Struct.pick(['window', 'frame', 'layer', 'focused', 'modal', 'prompting'])),
            parent: currentRef(original?.parent) ?? UndefinedOr.map(parent, (path) => lookUp(path).ref),
            children: controls.map(({ locator: control, opens, options = [], ...facts }) =>
                InterfaceElement.cases.control.make({ ...facts, ...lookUp(control), ...UndefinedOr.map(opens, (opened) => ({ opens: lookUp(opened).ref })), children: options.map(({ locator: option, ...listed }) => InterfaceElement.cases.option.make({ ...listed, ref: lookUp(option).ref })) }),
            ),
        });
        const nativeContainers = native.map((original) => UndefinedOr.match(replacements.get(original.ref), { onUndefined: () => ({ ...original, parent: currentRef(original.parent) }), onDefined: (described) => toContainer(described, original) }));
        const added = Array.difference(containers, [...replacements.values()]).map((described) => toContainer(described));
        const model: InterfaceTree = { ...tree, elements: InterfaceTree.nest([...nativeContainers, ...added]), ...UndefinedOr.map(pointerReducer.combine(tree.pointer, pointer), (merged) => ({ pointer: merged })) };
        return { model, sourcePaths: HashMap.fromIterable(Array.map(encoded, ([path]) => [lookUp(path).ref, path] as const)) };
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodePath = Schema.encodeSync(LocatorPath);

const choices = Optic.id<InterfaceDescription>()
    .key('containers')
    .forEach((container) => container.key('controls').forEach((control) => control.check(Schema.makeFilter(({ locator }) => Equal.equals(locator, CHOICE)))));
const pointerReducer = UndefinedOr.makeReducer(Combiner.make<typeof InterfaceTree.Pointer.Type>((pointer, update) => ({ ...(update.tool === undefined ? pointer : Struct.omit(pointer, ['tool', 'shortcut', 'help'])), ...update })));
const soleOfKind = <A extends { readonly kind: string }>(containers: readonly A[]) =>
    Record.filter(
        Array.groupBy(containers, ({ kind }): string => kind),
        Predicate.isTupleOf(1),
    );
const locators = (containers: readonly (typeof Container.Type)[]): readonly (typeof LocatorPath.Type)[] => Array.flatMap(containers, ({ locator, controls }) => [locator, ...Array.flatMap(controls, ({ locator: control, options = [] }) => [control, ...Array.map(options, Struct.get('locator'))])]);

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceDescription };
