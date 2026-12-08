import { Unmatched } from '@rasm/search/errors';
import { Array, Cause, Effect, Equal, Exit, Filter, Formatter, Function, HashMap, HashSet, Match, Optic, Option, Predicate, Record, Result, Schema, SchemaTransformation, Stream, Struct, Tuple } from 'effect';
import { Rpc, RpcGroup } from 'effect/rpc';
import { Action } from '#/action';
import { Element } from '#/element';
import { ApplicationFailure } from '#/failure';

// --- [TYPES] ---------------------------------------------------------------------------

type Tool = Omit<NonNullable<(typeof Control.Type)['options']>[number], 'locator'> & {
    readonly id: string;
};
type Source<E = never, R = never, EP = never, RP = never> = {
    readonly [Request in RpcGroup.Rpcs<typeof InterfaceDescription.Rpcs> as Request['_tag']]: (payload: Rpc.Payload<Request>) => Effect.Effect<Rpc.Success<Request>, E, R>;
} & {
    readonly roots: Effect.Effect<readonly (typeof Locator.Type)[], E, R>;
    readonly pointer?: Stream.Stream<typeof Pointer.Type, EP, RP>;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const TOOLBAR: typeof Locator.Type = [['toolbar' satisfies (typeof Container.Type)['kind'], 'tool' satisfies keyof typeof Pointer.Type]];
const CHOICE = Array.append(TOOLBAR, ['choice' satisfies (typeof Control.Type)['kind'], 'tool'] as const);
const CANVAS = Array.append(TOOLBAR, ['region' satisfies (typeof Control.Type)['kind'], 'canvas'] as const);

// --- [MODELS] --------------------------------------------------------------------------

const Locator = Schema.Struct({ key: Schema.Struct({ identifier: Schema.Struct({ value: Schema.String }) }), role: Schema.String }).pipe(
    Schema.decodeTo(Schema.Tuple([Schema.String, Schema.String]), SchemaTransformation.transform({ decode: ({ role, key }) => [role, key.identifier.value] as const, encode: ([role, value]) => ({ key: { identifier: { value } }, role }) })),
    Schema.NonEmptyArray,
    Schema.fromJsonString,
);
const Control = Element.cases.control.mapFields((fields) => ({
    ...Struct.omit(fields, ['_tag', 'ref', 'positional', 'alternate', 'disclosedBy', 'children']),
    locator: Locator,
    opens: Schema.optionalKey(Locator),
    options: Element.cases.option.mapFields((stated) => ({ ...Struct.omit(stated, ['_tag', 'ref', 'children']), locator: Locator })).pipe(Schema.Array, Schema.optionalKey),
}));
const Container = Element.cases.container.mapFields((fields) => ({ ...Struct.pick(fields, ['kind', 'title']), locator: Locator, parent: Schema.optionalKey(Locator), controls: Schema.Array(Control) }));
const Pointer = Element.Pointer.mapFields(Struct.omit(['cursor', 'draggingFrame']));
const PointerJson = Schema.toCodecJson(Pointer);
const Operation = Schema.TaggedUnion({ pointer: { locator: Locator, input: Action.Input }, press: { locator: Locator, to: Schema.optionalKey(Element.Value) } });
class InterfaceDescription extends Schema.Opaque<InterfaceDescription>()(
    Schema.Struct({ containers: Schema.Array(Container), pointer: Schema.optionalKey(Pointer) }).check(
        Schema.makeFilter(
            ({ containers }) => {
                const held = locators(containers);
                return HashSet.size(HashSet.fromIterable(held)) === held.length;
            },
            { expected: 'one locator per container, control, and option' },
        ),
        Schema.makeFilter(
            ({ containers }) => {
                const positions = HashMap.fromIterable(containers.map(({ locator }, at) => [locator, at] as const));
                return containers.every(({ parent }, at) => parent === undefined || positions.pipe(HashMap.get(parent), Option.match({ onNone: Function.constTrue, onSome: (owner) => owner < at })));
            },
            { expected: 'each container after its parent' },
        ),
    ),
) {
    // --- [CONTRACT]

    static readonly Locator = Locator;
    static readonly Rpcs = RpcGroup.make(
        Rpc.make('describe', { payload: { within: Schema.optionalKey(Locator) }, success: InterfaceDescription, error: ApplicationFailure.Thrown }),
        Rpc.make('operate', { payload: Operation, success: Schema.Union([Action.Route.cases.source, Schema.Void]), error: ApplicationFailure.Thrown }),
    );
    static readonly serve = <R = never, EP extends Error = never, RP = never>(source: Omit<Source<typeof ApplicationFailure.Thrown.Type, R, EP, RP>, 'roots'>) => ({
        handlers: InterfaceDescription.Rpcs.toLayer(Struct.pick(source, ['describe', 'operate'])),
        pointer: Stream.mapEffect(source.pointer ?? Stream.empty, (pointer) => Schema.encodeEffect(PointerJson)(pointer).pipe(Effect.orDie)).pipe(Stream.map((detail) => ({ name: 'pointer' satisfies keyof typeof InterfaceDescription.fields, target: Option.none(), detail: Option.some(detail) }))),
    });

    // --- [SOURCES]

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
        readonly options?: {
            readonly describe: (at: typeof Locator.Type) => Effect.Effect<readonly (typeof Control.Type)[], E, R>;
            readonly operate: (tool: string, path: Array.NonEmptyReadonlyArray<string>, to: (typeof Operation.cases.press.Type)['to']) => Effect.Effect<unknown, E, R>;
        };
        readonly pointer?: Effect.Effect<Omit<typeof Pointer.Type, 'tool' | 'shortcut' | 'help'>, E, R>;
        readonly canvas?: {
            readonly view: Effect.Effect<Option.Option<{ readonly frame: typeof Element.Frame.Type; readonly transform: readonly [a: number, b: number, c: number, d: number, tx: number, ty: number] }>, E, R>;
            readonly apply: (input: typeof Action.Input.Type) => Effect.Effect<Omit<typeof Action.Route.cases.source.Type, '_tag'>, E | Unmatched, R>;
        };
    }) => {
        const state = Effect.map(Effect.all([current, pointer], { concurrency: 'unbounded' }), ([tool, held]) => ({ tool, pointer: { ...held, ...Struct.pick(tool, ['shortcut', 'help']), tool: tool.label } satisfies typeof Pointer.Type }));
        const description = Effect.gen(function* () {
            const [now, tools, viewed] = yield* Effect.all([state, Effect.transposeOption(Option.fromUndefinedOr(listed)), Option.fromUndefinedOr(canvas).pipe(Option.map(Struct.get('view')), Effect.transposeOption)], { concurrency: 'unbounded' });
            const { tool } = now;
            const settings = yield* options?.describe(toolAt(tool.id)) ?? Effect.succeed([]);
            const listedTools = Option.getOrUndefined(tools);
            const choice = Control.make({
                locator: CHOICE,
                kind: 'choice',
                label: { text: 'tool' },
                value: { _tag: 'text', value: listedTools === undefined ? tool.id : tool.label },
                selected: 'attribute',
                ...(listedTools === undefined ? {} : { options: Array.map(listedTools, ({ id, ...facts }) => ({ ...facts, ...(id === tool.id ? Struct.omit(tool, ['id']) : {}), locator: toolAt(id) })) }),
            });
            const region = Option.flatMap(viewed, (view) => Option.map(view, ({ frame }) => Control.make({ locator: CANVAS, kind: 'region', label: { text: 'canvas' }, frame })));
            return InterfaceDescription.make({ containers: [{ locator: TOOLBAR, kind: 'toolbar', controls: [choice, ...settings, ...Option.toArray(region)] }], pointer: now.pointer });
        });
        const take = Effect.fnUntraced(function* (id: string) {
            yield* select(id);
            const taken = yield* current;
            return yield* Effect.when(Unmatched.of({ subject: 'active tool', query: Option.some(id), candidates: [taken.id, taken.label] }), Effect.succeed(taken.id !== id));
        });
        const reading = state.pipe(Effect.map(Struct.get('pointer')), Effect.result);
        return {
            roots: Effect.succeed([TOOLBAR]),
            describe: ({ within }: { readonly within?: typeof Locator.Type }) => (within === undefined || Equal.equals(within, TOOLBAR) ? description : Unmatched.of({ subject: 'toolbar container', query: Option.some(formatLocator(within)), candidates: [formatLocator(TOOLBAR)] })),
            operate: Operation.match({
                pointer: Effect.fnUntraced(function* ({ locator, input }: typeof Operation.cases.pointer.Type) {
                    if (canvas === undefined || !Equal.equals(locator, CANVAS)) {
                        return yield* Unmatched.of({ subject: 'canvas', query: Option.some(formatLocator(locator)), candidates: canvas === undefined ? [] : [formatLocator(CANVAS)] });
                    }
                    if ((input.button ?? 'left') !== 'left' || input.by !== undefined || input.edge !== undefined || (input.count ?? 1) !== 1) {
                        return yield* new Cause.IllegalArgumentError(`canvas accepts left press or drag only, received ${Formatter.format(Struct.pick(input, ['button', 'by', 'edge', 'count']))}`);
                    }
                    const held = Option.getOrUndefined(yield* canvas.view);
                    if (held === undefined) {
                        return yield* new Cause.NoSuchElementError('no active document');
                    }
                    const [[left, top]] = held.frame;
                    const [a, b, c, d, tx, ty] = held.transform;
                    const place = ([x, y, ...rest]: (typeof Action.Input.Type)['pointer']): (typeof Action.Input.Type)['pointer'] => [a * (x - left) + c * (y - top) + tx, b * (x - left) + d * (y - top) + ty, ...rest];
                    return Action.Route.cases.source.make(yield* canvas.apply({ ...input, pointer: place(input.pointer), ...(input.path === undefined ? {} : { path: Array.map(input.path, place) }) }));
                }),
                press: Effect.fnUntraced(function* ({ locator, to }: typeof Operation.cases.press.Type) {
                    const target = Equal.equals([Array.headNonEmpty(locator)], TOOLBAR) ? Option.getOrUndefined(Array.get(locator, 1)) : undefined;
                    if (target === undefined) {
                        return yield* Unmatched.of({ subject: 'toolbar control', query: Option.some(formatLocator(locator)) });
                    }
                    const [role, key] = target;
                    const below = Array.map(Array.drop(locator, 2), Tuple.get(1));
                    yield* Match.value({ role, path: Array.isReadonlyArrayNonEmpty(below) ? below : undefined, to }).pipe(
                        Match.withReturnType<Effect.Effect<unknown, E | Unmatched | Cause.IllegalArgumentError, R>>(),
                        Match.when({ role: 'choice', path: Match.undefined, to: Match.string }, ({ to: named }) =>
                            Effect.flatMap(
                                listed === undefined
                                    ? Effect.succeed(named)
                                    : listed.pipe(
                                          Effect.flatMap((tools) => Unmatched.single(tools, { subject: 'tool', query: Option.some(named), names: ({ id, label }) => [label, id] })),
                                          Effect.map(Struct.get('id')),
                                      ),
                                take,
                            ),
                        ),
                        Match.when({ role: 'tool', path: Match.undefined, to: Match.undefined }, () => take(key)),
                        Match.when({ role: 'tool', path: Match.defined }, ({ path }) =>
                            Effect.gen(function* () {
                                if (options === undefined) {
                                    return yield* Unmatched.of({ subject: 'tool option', query: Option.some(key) });
                                }
                                const { id } = yield* current;
                                if (id !== key) {
                                    return yield* Unmatched.of({ subject: 'current tool option', query: Option.some(key), candidates: [id] });
                                }
                                return yield* options.operate(key, path, to);
                            }),
                        ),
                        Match.orElse(() => new Cause.IllegalArgumentError(`${role} ${key}: expected tool name for choice, no value for tool, or option value, received ${typeof to}`)),
                    );
                    return yield* Effect.void;
                }),
            }),
            ...(changes === undefined
                ? {}
                : {
                      pointer: Effect.map(reading, (seed) =>
                          changes.pipe(
                              Stream.mapEffect(() => reading),
                              Stream.prepend([seed]),
                              Stream.changesWith((last, next) => Result.isFailure(last) && Result.isFailure(next)),
                              Stream.tap(Result.match({ onSuccess: () => Effect.void, onFailure: (error) => Effect.logWarning('pointer read failed', Cause.fail(error)) })),
                              Stream.filterMap(Function.identity),
                              Stream.changes,
                              Stream.drop(Result.isSuccess(seed) ? 1 : 0),
                          ),
                      ).pipe(Stream.unwrap),
                  }),
        };
    };
    static readonly merge: {
        <E2 = never, R2 = never, EP2 = never, RP2 = never>(that: Source<E2, R2, EP2, RP2>): <E1 = never, R1 = never, EP1 = never, RP1 = never>(self: Source<E1, R1, EP1, RP1>) => Required<Source<E1 | E2 | Unmatched, R1 | R2, never, RP1 | RP2>>;
        <E1 = never, R1 = never, EP1 = never, RP1 = never, E2 = never, R2 = never, EP2 = never, RP2 = never>(self: Source<E1, R1, EP1, RP1>, that: Source<E2, R2, EP2, RP2>): Required<Source<E1 | E2 | Unmatched, R1 | R2, never, RP1 | RP2>>;
    } = Function.dual(2, <E1, R1, EP1, RP1, E2, R2, EP2, RP2>(self: Source<E1, R1, EP1, RP1>, that: Source<E2, R2, EP2, RP2>): Required<Source<E1 | E2 | Unmatched, R1 | R2, never, RP1 | RP2>> => {
        const [first, second]: readonly [Source<E1 | E2, R1 | R2, EP1 | EP2, RP1 | RP2>, Source<E1 | E2, R1 | R2, EP1 | EP2, RP1 | RP2>] = [self, that];
        const owner = Effect.fnUntraced(function* (locator: typeof Locator.Type) {
            const root: typeof Locator.Type = [Array.headNonEmpty(locator)];
            const [firstRoots, secondRoots] = yield* Effect.all([first.roots, second.roots], { concurrency: 'unbounded' });
            if (Array.contains(firstRoots, root)) {
                return first;
            }
            if (Array.contains(secondRoots, root)) {
                return second;
            }
            return yield* Unmatched.of({ subject: 'interface source root', query: Option.some(formatLocator(root)), candidates: Array.map([...firstRoots, ...secondRoots], formatLocator) });
        });
        return {
            roots: Effect.all([first.roots, second.roots], { concurrency: 'unbounded' }).pipe(Effect.map(Array.flatten)),
            describe: Effect.fnUntraced(function* ({ within }) {
                if (within !== undefined) {
                    const source = yield* owner(within);
                    return yield* source.describe({ within });
                }
                const exits = yield* Effect.all([Effect.exit(first.describe({})), Effect.exit(second.describe({}))], { concurrency: 'unbounded' });
                yield* Exit.asVoidAll(exits);
                const described = Array.filterMap(exits, Exit.filterValue);
                const pointers = Array.flatMap(described, Function.flow(Struct.get('pointer'), Array.fromNullishOr));
                return InterfaceDescription.make({
                    containers: Array.flatMap(described, Struct.get('containers')),
                    ...(Array.isReadonlyArrayNonEmpty(pointers) ? { pointer: pointers.reduce(overlay) } : {}),
                });
            }),
            operate: (payload) => Effect.flatMap(owner(payload.locator), (source) => source.operate(payload)),
            pointer: Stream.mergeAll(
                Array.flatMap([first, second], ({ pointer }) => (pointer === undefined ? [] : [Stream.ignoreCause(pointer, { log: 'Error' })])),
                { concurrency: 'unbounded' },
            ),
        };
    });

    // --- [OPERATIONS]

    static readonly applyTools = (described: InterfaceDescription, { tools, toolbar = [] }: { readonly tools: HashMap.HashMap<string, Partial<Omit<Tool, 'id'>>>; readonly toolbar?: readonly string[] }): InterfaceDescription => {
        const found = Option.getOrUndefined(Array.findFirst(Array.flatMap(described.containers, Struct.get('controls')), ({ locator }) => Equal.equals(locator, CHOICE)));
        if (found === undefined) {
            return described;
        }
        const complete = (id: string, stated: Partial<Omit<Tool, 'id'>>) => {
            const declared = HashMap.get(tools, id).pipe(Option.getOrElse((): Partial<Omit<Tool, 'id'>> => ({})));
            return { ...declared, ...stated, label: stated.label === undefined || stated.label === id ? (declared.label ?? id) : stated.label };
        };
        const { options = [], value } = found;
        const idOf = ({ locator }: (typeof options)[number]) => Array.lastNonEmpty(locator)[1];
        const byId = Record.fromIterableWith(options, (option) => [idOf(option), option] as const);
        const text = Option.fromUndefinedOr(value).pipe(Option.filterMap(Filter.tagged<NonNullable<(typeof Control.Type)['value']>>()('text')), Option.map(Struct.get('value')));
        const current = Option.flatMap(text, (label) => Array.findFirst(options, (option) => option.label === label));
        const declared = Array.map(Array.dedupe([...Array.map(options, idOf), ...toolbar]), (id) => ({ ...complete(id, byId[id] ?? {}), locator: toolAt(id) }));
        const read: typeof Pointer.Type = described.pointer ?? {};
        const activeId = current.pipe(Option.map(idOf), Option.orElse(Function.constant(text)), Option.getOrUndefined);
        const pointer = activeId === undefined ? described.pointer : { ...read, ...Struct.renameKeys(complete(activeId, Struct.renameKeys(Struct.pick(read, ['tool', 'shortcut', 'help']), { tool: 'label' })), { label: 'tool' }) };
        const choice = {
            ...Option.map(current, (option) => ({ value: { _tag: 'text' as const, value: complete(idOf(option), option).label } })).pipe(Option.getOrUndefined),
            ...(Array.isReadonlyArrayNonEmpty(declared) ? { options: declared } : {}),
        };
        const updated = containerControls.modifyAll(Array.map((control) => (Equal.equals(control.locator, CHOICE) ? { ...control, ...choice } : control)))(described);
        return InterfaceDescription.make({ containers: updated.containers, ...(pointer === undefined ? {} : { pointer }) });
    };
    static readonly compose = Effect.fnUntraced(function* <E, R>(tree: typeof Element.InterfaceTree.Type, description: InterfaceDescription, intern: (locators: readonly (typeof Element.Locator.Type)[]) => Effect.Effect<readonly (typeof Element.Ref.Type)[], E, R>) {
        const allControls = Array.flatMap(description.containers, Struct.get('controls'));
        const paths = Array.dedupe([...locators(description.containers), ...Array.flatMap(description.containers, Function.flow(Struct.get('parent'), Array.fromNullishOr)), ...Array.flatMap(allControls, Function.flow(Struct.get('opens'), Array.fromNullishOr))]);
        const texts = yield* Effect.forEach(paths, (path) => Effect.orDie(Schema.encodeEffect(Locator)(path)));
        const refs = yield* intern(texts);
        if (refs.length < paths.length) {
            return yield* new Cause.NoSuchElementError(`intern returned ${refs.length} references for ${paths.length} locators`);
        }
        const interned = HashMap.fromIterable(
            Array.zip(
                paths,
                Array.zipWith(texts, refs, (locator, ref) => ({ locator, ref })),
            ),
        );
        const at = (path: typeof Locator.Type) => interned.pipe(HashMap.get(path), Option.getOrThrow);
        const paired = Record.intersection(singles(Array.filter(description.containers, ({ parent }) => parent === undefined)), singles(containersIn(tree.elements)), ([stated], [held]) => [stated.locator, held] as const);
        const replaced = HashMap.fromIterable(Record.values(paired));
        const levels = HashSet.fromIterable(Array.map(description.containers, Struct.get('locator')));
        const placed = Array.map(description.containers, ({ locator, parent, controls, ...stated }) => {
            const swap = replaced.pipe(HashMap.get(locator), Option.getOrUndefined);
            const nest = parent !== undefined && HashSet.has(levels, parent) ? at(parent).ref : undefined;
            const node: typeof Element.cases.container.Type = {
                ...at(locator),
                ...stated,
                _tag: 'container',
                closed: false,
                modal: false,
                prompting: false,
                ...(swap === undefined ? {} : Struct.pick(swap, ['window', 'frame', 'layer', 'focused', 'modal', 'prompting'])),
                text: [],
                truncated: false,
                opaque: false,
                children: [
                    ...Array.map(controls, ({ locator: control, opens, options = [], ...facts }: typeof Control.Type): typeof Element.cases.control.Type => ({
                        ...facts,
                        ...at(control),
                        _tag: 'control',
                        positional: false,
                        ...(opens === undefined ? {} : { opens: at(opens).ref }),
                        children: Array.map(options, ({ locator: option, ...listed }) => ({ ...listed, ref: at(option).ref, _tag: 'option', children: [] })),
                    })),
                    ...(swap === undefined ? [] : Array.filter(swap.children, Element.isAnyOf(['container']))),
                ],
            };
            return { node, swap, nest };
        });
        const swaps = new Map(Array.flatMap(placed, ({ node, swap }) => (swap === undefined ? [] : [[swap, node] as const])));
        const nests = Map.groupBy(
            Array.filterMap(placed, ({ node, nest }) => (nest === undefined ? Result.failVoid : Result.succeed({ node, nest }))),
            Struct.get('nest'),
        );
        const graft = (elements: (typeof Element.InterfaceTree.Type)['elements']): (typeof Element.InterfaceTree.Type)['elements'] =>
            Array.map(
                elements,
                Element.matchOrElse(
                    {
                        container: (held) => {
                            const now = swaps.get(held) ?? held;
                            return { ...now, children: graft([...now.children, ...(nests.get(now.ref) ?? []).map(Struct.get('node'))]) };
                        },
                    },
                    Function.identity,
                ),
            );
        return {
            model: {
                ...tree,
                elements: graft([...tree.elements, ...Array.flatMap(placed, ({ node, swap, nest }) => (swap === undefined && nest === undefined ? [node] : []))]),
                ...(description.pointer === undefined ? {} : { pointer: overlay<NonNullable<(typeof Element.InterfaceTree.Type)['pointer']>>(tree.pointer ?? description.pointer, description.pointer) }),
            } satisfies typeof Element.InterfaceTree.Type,
            routes: HashMap.fromIterable(Array.zip(refs, paths)),
        };
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatLocator = (locator: typeof Locator.Type) => Formatter.format(locator);
const containersIn = (elements: (typeof Element.InterfaceTree.Type)['elements']): readonly (typeof Element.cases.container.Type)[] => Array.filter(elements, Element.isAnyOf(['container'])).flatMap((container) => [container, ...containersIn(container.children)]);
const containerControls = Optic.id<InterfaceDescription>()
    .key('containers')
    .forEach((container) => container.key('controls'));
const overlay = <A extends typeof Pointer.Type>(under: A, over: typeof Pointer.Type) => ({ ...(over.tool === undefined ? under : Struct.omit(under, ['tool', 'shortcut', 'help'])), ...over });
const toolAt = (id: string) => Array.append(TOOLBAR, ['tool', id] as const);
const singles = <A extends { readonly kind: string }>(held: readonly A[]) =>
    Record.filter(
        Array.groupBy(held, ({ kind }): string => kind),
        Predicate.isTupleOf(1),
    );
const locators = (containers: readonly (typeof Container.Type)[]): readonly (typeof Locator.Type)[] => Array.flatMap(containers, ({ locator, controls }) => [locator, ...Array.flatMap(controls, ({ locator: control, options = [] }) => [control, ...Array.map(options, Struct.get('locator'))])]);

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceDescription };
