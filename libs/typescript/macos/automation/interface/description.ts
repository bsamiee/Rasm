import { SearchError } from '@rasm/search/errors';
import { lookup } from '@rasm/search/lookup';
import { Array, Cause, Combiner, Effect, Equal, Exit, Formatter, Function, flow, HashMap, Iterable, Match, Optic, Option, Predicate, Record, Result, Schema, SchemaTransformation, Stream, Struct, Tuple, UndefinedOr } from 'effect';
import { Rpc, RpcGroup } from 'effect/rpc';
import { Action } from '#/action';
import { AutomationError } from '#/errors';
import { InterfaceElement } from '#/interface/element';
import { InterfaceTree } from '#/interface/tree';

// --- [VALUES] --------------------------------------------------------------------------

const TOOLBAR: typeof LocatorPath.Type = [['toolbar' satisfies (typeof Container.Type)['kind'], 'tool' satisfies keyof typeof Pointer.Type]];
const CHOICE = Array.append(TOOLBAR, ['choice' satisfies (typeof Control.Type)['kind'], 'tool'] as const);
const CANVAS = Array.append(TOOLBAR, ['region' satisfies (typeof Control.Type)['kind'], 'canvas'] as const);

// --- [TYPES] ---------------------------------------------------------------------------

type Tool = Omit<NonNullable<(typeof Control.Type)['options']>[number], 'locator'> & { readonly id: string };
type Source<E = never, R = never, EP = never, RP = never> = {
    readonly [Request in RpcGroup.Rpcs<typeof InterfaceDescription.Rpcs> as Request['_tag']]: (payload: Rpc.Payload<Request>) => Effect.Effect<Rpc.Success<Request>, E, R>;
} & { readonly roots: Effect.Effect<readonly (typeof LocatorPath.Type)[], E, R>; readonly pointer?: Stream.Stream<typeof Pointer.Type, EP, RP> };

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
    static readonly Rpcs = RpcGroup.make(
        Rpc.make('describe', { payload: { within: Schema.optionalKey(LocatorPath) }, success: InterfaceDescription, error: AutomationError.Thrown }),
        Rpc.make('operate', { payload: Operation, success: Schema.Union([Action.Route.cases.source, Schema.Void]), error: AutomationError.Thrown }),
    );
    static readonly serve = <E = never, R = never, EP extends Error = never, RP = never>({ describe, operate, pointer = Stream.empty }: Omit<Source<E, R, EP, RP>, 'roots'>) => ({
        handlers: InterfaceDescription.Rpcs.toLayer({ describe: flow(describe, Effect.mapError(AutomationError.classify)), operate: flow(operate, Effect.mapError(AutomationError.classify)) }),
        pointer: Stream.map(pointer, (held) => ({ name: 'pointer' satisfies keyof typeof InterfaceDescription.fields, target: Option.none(), detail: Option.some(encodePointer(held)) })),
    });

    static readonly fromToolbar = <E, R, EC = never, RC = never>({
        current,
        listed,
        select,
        changes,
        options,
        pointer = Effect.succeed({}),
        canvas,
    }: {
        readonly current: Effect.Effect<Tool, E, R>;
        readonly listed?: Effect.Effect<readonly Tool[], E, R>;
        readonly select: (id: string) => Effect.Effect<unknown, E, R>;
        readonly changes?: Stream.Stream<unknown, EC, RC>;
        readonly options?: { readonly describe: (at: typeof LocatorPath.Type) => Effect.Effect<readonly (typeof Control.Type)[], E, R>; readonly operate: (tool: string, path: Array.NonEmptyReadonlyArray<string>, to: (typeof Operation.cases.press.Type)['to']) => Effect.Effect<unknown, E, R> };
        readonly pointer?: Effect.Effect<Omit<typeof Pointer.Type, 'tool' | 'shortcut' | 'help'>, E, R>;
        readonly canvas?: {
            readonly view: Effect.Effect<Option.Option<{ readonly frame: typeof InterfaceElement.Frame.Type; readonly transform: readonly [a: number, b: number, c: number, d: number, tx: number, ty: number] }>, E, R>;
            readonly apply: (input: typeof Action.PointerInput.Type) => Effect.Effect<Omit<typeof Action.Route.cases.source.Type, '_tag'>, E | SearchError, R>;
        };
    }) => {
        const state = Effect.zipWith(current, pointer, (tool, held) => ({ tool, pointer: { ...held, ...Struct.pick(tool, ['shortcut', 'help']), tool: tool.label } satisfies typeof Pointer.Type }), { concurrent: true });
        const description = Effect.gen(function* () {
            const [{ tool, pointer: read }, tools, view] = yield* Effect.all([state, listed ?? Effect.undefined, canvas?.view ?? Effect.succeedNone], { concurrency: 'unbounded' });
            const settings = yield* options?.describe(toolAt(tool.id)) ?? Effect.succeed([]);
            const choice: typeof Control.Type = {
                locator: CHOICE,
                kind: 'choice',
                label: { text: 'tool' },
                selected: 'attribute',
                value: { _tag: 'text', value: tools === undefined ? tool.id : tool.label },
                ...UndefinedOr.map(tools, (every) => ({ options: Array.map(every, ({ id, ...facts }) => ({ ...facts, ...(id === tool.id && Struct.omit(tool, ['id'])), locator: toolAt(id) })) })),
            };
            const region = Option.map(view, ({ frame }): typeof Control.Type => ({ locator: CANVAS, kind: 'region', label: { text: 'canvas' }, frame }));
            return InterfaceDescription.make({ containers: [{ locator: TOOLBAR, kind: 'toolbar', controls: [choice, ...settings, ...Option.toArray(region)] }], pointer: read });
        });
        const take = (id: string) =>
            Effect.andThen(select(id), current).pipe(
                Effect.filterOrFail(
                    (taken) => taken.id === id,
                    (taken) => SearchError.from({ _tag: 'Missing' }, 'active tool', { query: id, candidates: [taken.id, taken.label] })(),
                ),
            );
        const reading = state.pipe(Effect.map(Struct.get('pointer')), Effect.result);
        return {
            roots: Effect.succeed([TOOLBAR]),
            describe: ({ within }: { readonly within?: typeof LocatorPath.Type }) => (within === undefined || Equal.equals(within, TOOLBAR) ? description : Effect.fail(SearchError.from({ _tag: 'Missing' }, 'toolbar container', { query: Formatter.format(within), candidates: [Formatter.format(TOOLBAR)] })())),
            operate: Operation.match({
                pointer: Effect.fnUntraced(function* ({ locator, input }: typeof Operation.cases.pointer.Type): Effect.fn.Return<typeof Action.Route.cases.source.Type, E | SearchError | Cause.NoSuchElementError, R> {
                    const active = yield* Effect.fromOption(Equal.equals(locator, CANVAS) ? Option.fromUndefinedOr(canvas) : Option.none(), () => SearchError.from({ _tag: 'Missing' }, 'canvas', { query: Formatter.format(locator), candidates: canvas === undefined ? [] : [Formatter.format(CANVAS)] })());
                    const {
                        frame: [[left, top]],
                        transform: [a, b, c, d, tx, ty],
                    } = yield* Effect.fromOption(yield* active.view, () => new Cause.NoSuchElementError('no active document'));
                    const place = ([x, y, ...rest]: (typeof Action.PointerInput.Type)['pointer']): (typeof Action.PointerInput.Type)['pointer'] => [a * (x - left) + c * (y - top) + tx, b * (x - left) + d * (y - top) + ty, ...rest];
                    return Action.Route.cases.source.make(yield* active.apply({ ...input, pointer: place(input.pointer), ...UndefinedOr.map(input.path, (path) => ({ path: Array.map(path, place) })) }));
                }),
                press: Effect.fnUntraced(function* ({ locator, to }: typeof Operation.cases.press.Type): Effect.fn.Return<void, E | SearchError | Cause.IllegalArgumentError, R> {
                    const [root, control, ...below] = locator;
                    const [role, key] = yield* Effect.fromOption(Equal.equals([root], TOOLBAR) ? Option.fromUndefinedOr(control) : Option.none(), () => SearchError.from({ _tag: 'Missing' }, 'toolbar control', { query: Formatter.format(locator) })());
                    yield* Match.value({ role, path: Array.map(below, Tuple.get(1)), to }).pipe(
                        Match.withReturnType<Effect.Effect<unknown, E | SearchError | Cause.IllegalArgumentError, R>>(),
                        Match.when(
                            { role: 'choice', path: Array.isReadonlyArrayEmpty, to: Match.string },
                            ({ to: named }) =>
                                listed?.pipe(
                                    Effect.flatMap((tools) => lookup(tools, { subject: 'tool', name: named, names: ({ id, label }) => [label, id] })),
                                    Effect.flatMap(({ id }) => take(id)),
                                ) ?? take(named),
                        ),
                        Match.when({ role: 'tool', path: Array.isReadonlyArrayEmpty, to: Match.undefined }, () => take(key)),
                        Match.when({ role: 'tool', path: Array.isReadonlyArrayNonEmpty }, ({ path }) =>
                            Effect.fromOption(Option.fromUndefinedOr(options), SearchError.from({ _tag: 'Missing' }, 'tool option', { query: key })).pipe(
                                Effect.tap(() =>
                                    Effect.filterOrFail(
                                        current,
                                        ({ id }) => id === key,
                                        ({ id }) => SearchError.from({ _tag: 'Missing' }, 'current tool option', { query: key, candidates: [id] })(),
                                    ),
                                ),
                                Effect.flatMap((toolOptions) => toolOptions.operate(key, path, to)),
                            ),
                        ),
                        Match.orElse(() => Effect.fail(new Cause.IllegalArgumentError(`${role} ${key}: expected tool name for choice, no value for tool, or option value, received ${typeof to}`))),
                    );
                }),
            }),
            ...UndefinedOr.map(changes, (noticed) => ({
                pointer: Effect.map(reading, (seed) =>
                    noticed.pipe(
                        Stream.mapEffect(() => reading),
                        Stream.prepend([seed]),
                        Stream.changesWith((last, next) => Result.isFailure(last) && Result.isFailure(next)),
                        Stream.tap((read) => Effect.ignore(Effect.fromResult(read), { log: 'Warn', message: 'pointer read failed' })),
                        Stream.filterMap(Function.identity),
                        Stream.changes,
                        Stream.drop(Result.isSuccess(seed) ? 1 : 0),
                    ),
                ).pipe(Stream.unwrap),
            })),
        };
    };
    static readonly merge: {
        <E2 = never, R2 = never, EP2 = never, RP2 = never>(that: Source<E2, R2, EP2, RP2>): <E1 = never, R1 = never, EP1 = never, RP1 = never>(self: Source<E1, R1, EP1, RP1>) => Required<Source<E1 | E2 | SearchError, R1 | R2, never, RP1 | RP2>>;
        <E1 = never, R1 = never, EP1 = never, RP1 = never, E2 = never, R2 = never, EP2 = never, RP2 = never>(self: Source<E1, R1, EP1, RP1>, that: Source<E2, R2, EP2, RP2>): Required<Source<E1 | E2 | SearchError, R1 | R2, never, RP1 | RP2>>;
    } = Function.dual(2, <E1, R1, EP1, RP1, E2, R2, EP2, RP2>(self: Source<E1, R1, EP1, RP1>, that: Source<E2, R2, EP2, RP2>): Required<Source<E1 | E2 | SearchError, R1 | R2, never, RP1 | RP2>> => {
        const sources: readonly Source<E1 | E2, R1 | R2, EP1 | EP2, RP1 | RP2>[] = [self, that];
        const owner = Effect.fnUntraced(function* (locator: typeof LocatorPath.Type) {
            const root: typeof LocatorPath.Type = [Array.headNonEmpty(locator)];
            const rooted = yield* Effect.forEach(sources, (source) => Effect.map(source.roots, (roots) => [source, roots] as const), { concurrency: 'unbounded' });
            return yield* Array.findFirst(rooted, ([, roots]) => Array.contains(roots, root)).pipe(
                Option.map(Tuple.get(0)),
                Effect.fromOption(() => SearchError.from({ _tag: 'Missing' }, 'interface source root', { query: Formatter.format(root), candidates: rooted.flatMap(([, roots]) => roots.map((held) => Formatter.format(held))) })()),
            );
        });
        return {
            roots: Effect.map(Effect.forEach(sources, Struct.get('roots'), { concurrency: 'unbounded' }), Array.flatten),
            describe: ({ within }) =>
                UndefinedOr.match(within, {
                    onDefined: (locator) => Effect.flatMap(owner(locator), (source) => source.describe({ within: locator })),
                    onUndefined: Effect.fnUntraced(function* () {
                        const exits = yield* Effect.forEach(sources, (source) => Effect.exit(source.describe({})), { concurrency: 'unbounded' });
                        yield* Exit.asVoidAll(exits);
                        const descriptions = Array.filterMap(exits, Exit.filterValue);
                        const pointer = overlay.combineAll(Iterable.map(descriptions, Struct.get('pointer')));
                        return InterfaceDescription.make({ containers: Array.flatMap(descriptions, Struct.get('containers')), ...UndefinedOr.map(pointer, (held) => ({ pointer: held })) });
                    }),
                }),
            operate: (payload) => Effect.flatMap(owner(payload.locator), (source) => source.operate(payload)),
            pointer: Stream.mergeAll(
                Array.map(sources, ({ pointer = Stream.empty }) => Stream.ignoreCause(pointer, { log: 'Error' })),
                { concurrency: 'unbounded' },
            ),
        };
    });

    static readonly applyTools = (described: InterfaceDescription, { tools, toolbar = [] }: { readonly tools: HashMap.HashMap<string, Partial<Omit<Tool, 'id'>>>; readonly toolbar?: readonly string[] }): InterfaceDescription =>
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
                const declared = Array.map(Array.dedupe([...held.keys(), ...toolbar]), (id) => ({ ...complete(id, held.get(id)), locator: toolAt(id) }));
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
        const levels: HashMap.HashMap<typeof LocatorPath.Type | undefined, typeof InterfaceElement.Ref.Type> = HashMap.fromIterable(Array.map(containers, ({ locator }) => [locator, at(locator).ref] as const));
        const replaced = new Map(Record.values(Record.intersection(singles(Array.filter(containers, ({ parent }) => parent === undefined)), singles(containersIn(tree.elements)), ([stated], [held]) => [stated, held] as const)));
        const sites = Map.groupBy(containers, (container) => replaced.get(container) ?? levels.pipe(HashMap.get(container.parent), Option.getOrUndefined));
        const place =
            (held?: typeof InterfaceElement.cases.container.Type) =>
            ({ locator, controls, ...container }: typeof Container.Type) => ({
                ...InterfaceElement.cases.container.make({ ...at(locator), ...Struct.omit(container, ['parent']) }),
                ...UndefinedOr.map(held, Struct.pick(['window', 'frame', 'layer', 'focused', 'modal', 'prompting'])),
                children: [
                    ...Array.map(controls, ({ locator: control, opens, options = [], ...facts }: typeof Control.Type) =>
                        InterfaceElement.cases.control.make({ ...facts, ...at(control), ...UndefinedOr.map(opens, (opened) => ({ opens: at(opened).ref })), children: Array.map(options, ({ locator: option, ...listed }) => InterfaceElement.cases.option.make({ ...listed, ref: at(option).ref })) }),
                    ),
                    ...Array.filter(held?.children ?? [], InterfaceElement.isAnyOf(['container'])),
                ],
            });
        const graft = (elements: readonly InterfaceElement[]): readonly InterfaceElement[] =>
            Array.map(
                elements,
                InterfaceElement.matchOrElse(
                    {
                        container: (held) => {
                            const [now = held] = (sites.get(held) ?? []).map(place(held));
                            return { ...now, children: graft([...now.children, ...(sites.get(now.ref) ?? []).map(place())]) };
                        },
                    },
                    Function.identity,
                ),
            );
        return { model: { ...tree, elements: graft([...tree.elements, ...(sites.get(undefined) ?? []).map(place())]), ...UndefinedOr.map(overlay.combine(tree.pointer, pointer), (merged) => ({ pointer: merged })) } satisfies InterfaceTree, sourcePaths: HashMap.fromIterable(Array.zip(refs, paths)) };
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodePath = Schema.encodeSync(LocatorPath);
const encodePointer = Schema.encodeSync(Pointer);

const containersIn = (elements: readonly InterfaceElement[]): readonly (typeof InterfaceElement.cases.container.Type)[] => Array.flatMap(elements, InterfaceElement.matchOrElse({ container: (held) => [held, ...containersIn(held.children)] }, Array.empty));
const choices = Optic.id<InterfaceDescription>()
    .key('containers')
    .forEach((container) => container.key('controls').forEach((control) => control.check(Schema.makeFilter(({ locator }) => Equal.equals(locator, CHOICE)))));
const overlay = UndefinedOr.makeReducer(Combiner.make<typeof InterfaceTree.Pointer.Type>((under, over) => ({ ...(over.tool === undefined ? under : Struct.omit(under, ['tool', 'shortcut', 'help'])), ...over })));
const toolAt = (id: string) => Array.append(TOOLBAR, ['tool', id] as const);
const singles = <A extends { readonly kind: string }>(held: readonly A[]) =>
    Record.filter(
        Array.groupBy(held, ({ kind }): string => kind),
        Predicate.isTupleOf(1),
    );
const locators = (containers: readonly (typeof Container.Type)[]): readonly (typeof LocatorPath.Type)[] => Array.flatMap(containers, ({ locator, controls }) => [locator, ...Array.flatMap(controls, ({ locator: control, options = [] }) => [control, ...Array.map(options, Struct.get('locator'))])]);

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceDescription };
