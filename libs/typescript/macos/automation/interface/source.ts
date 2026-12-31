import { SearchError } from '@rasm/search/errors';
import { lookup } from '@rasm/search/lookup';
import { Array, Cause, Data, Effect, Equal, Exit, Formatter, Function, Match, Option, Result, Schema, Stream, Struct, Tuple, UndefinedOr } from 'effect';
import { Action } from '#/action';
import { AutomationError } from '#/errors';
import { InterfaceDescription } from '#/interface/description';
import { InterfaceRpcs } from '#/interface/rpcs';

// --- [VALUES] --------------------------------------------------------------------------

const { Toolbar } = InterfaceDescription;

// --- [TYPES] ---------------------------------------------------------------------------

type LocatorPath = typeof InterfaceDescription.LocatorPath.Type;
type Tool = Omit<NonNullable<(typeof InterfaceDescription.Control.Type)['options']>[number], 'locator'> & { readonly id: string };

class InterfaceSource<E = never, R = never, EP = never, RP = never> extends Data.Class<{
    readonly roots: Effect.Effect<readonly LocatorPath[], E, R>;
    readonly describe: (payload: { readonly within?: LocatorPath }) => Effect.Effect<InterfaceDescription, E, R>;
    readonly operate: (payload: typeof InterfaceDescription.Operation.Type) => Effect.Effect<typeof Action.Route.cases.source.Type | void, E, R>;
    readonly pointer?: Stream.Stream<typeof InterfaceDescription.Pointer.Type, EP, RP>;
}> {
    static readonly toolbar = <E1, R1, EC = never, RC = never>({
        activeTool,
        tools,
        selectTool,
        changes,
        options,
        pointer = Effect.succeed({}),
        canvas,
    }: {
        readonly activeTool: Effect.Effect<Tool, E1, R1>;
        readonly tools?: Effect.Effect<readonly Tool[], E1, R1>;
        readonly selectTool: (id: string) => Effect.Effect<unknown, E1, R1>;
        readonly changes?: Stream.Stream<unknown, EC, RC>;
        readonly options?: {
            readonly describe: (tool: LocatorPath) => Effect.Effect<readonly (typeof InterfaceDescription.Control.Type)[], E1, R1>;
            readonly operate: (tool: string, path: Array.NonEmptyReadonlyArray<string>, to: (typeof InterfaceDescription.Operation.cases.press.Type)['to']) => Effect.Effect<unknown, E1, R1>;
        };
        readonly pointer?: Effect.Effect<Omit<typeof InterfaceDescription.Pointer.Type, 'tool' | 'shortcut' | 'help'>, E1, R1>;
        readonly canvas?: {
            readonly view: Effect.Effect<Option.Option<{ readonly frame: NonNullable<(typeof InterfaceDescription.Control.Type)['frame']>; readonly transform: readonly [a: number, b: number, c: number, d: number, tx: number, ty: number] }>, E1, R1>;
            readonly apply: (input: typeof Action.PointerInput.Type) => Effect.Effect<Omit<typeof Action.Route.cases.source.Type, '_tag'>, E1 | SearchError, R1>;
        };
    }): InterfaceSource<E1 | SearchError | Cause.IllegalArgumentError | Cause.NoSuchElementError, R1, EC, R1 | RC> => {
        const state = Effect.zipWith(activeTool, pointer, (tool, facts) => ({ tool, pointer: { ...facts, ...Struct.pick(tool, ['shortcut', 'help']), tool: tool.label } satisfies typeof InterfaceDescription.Pointer.Type }), { concurrent: true });
        const description = Effect.gen(function* () {
            const [{ tool, pointer: read }, declared, view] = yield* Effect.all([state, tools ?? Effect.undefined, canvas?.view ?? Effect.succeedNone], { concurrency: 'unbounded' });
            const settings = yield* options?.describe(Toolbar.tool(tool.id)) ?? Effect.succeed([]);
            const choice: typeof InterfaceDescription.Control.Type = {
                locator: Toolbar.choice,
                kind: 'choice',
                label: { text: 'tool' },
                selected: 'attribute',
                value: { _tag: 'text', value: declared === undefined ? tool.id : tool.label },
                ...UndefinedOr.map(declared, (every) => ({ options: Array.map(every, ({ id, ...facts }) => ({ ...facts, ...(id === tool.id && Struct.omit(tool, ['id'])), locator: Toolbar.tool(id) })) })),
            };
            const region = Option.map(view, ({ frame }): typeof InterfaceDescription.Control.Type => ({ locator: Toolbar.canvas, kind: 'region', label: { text: 'canvas' }, frame }));
            return InterfaceDescription.make({ containers: [{ locator: Toolbar.root, kind: 'toolbar', controls: [choice, ...settings, ...Option.toArray(region)] }], pointer: read });
        });
        const selectAndConfirm = (id: string) =>
            Effect.andThen(selectTool(id), activeTool).pipe(
                Effect.filterOrFail(
                    (tool) => tool.id === id,
                    (tool) => SearchError.from({ _tag: 'Missing' }, 'active tool', { query: id, candidates: [tool.id, tool.label] })(),
                ),
            );
        const readPointer = state.pipe(Effect.map(Struct.get('pointer')), Effect.result);
        return new InterfaceSource<E1 | SearchError | Cause.IllegalArgumentError | Cause.NoSuchElementError, R1, EC, R1 | RC>({
            roots: Effect.succeed([Toolbar.root]),
            describe: ({ within }: { readonly within?: LocatorPath }) => (within === undefined || Equal.equals(within, Toolbar.root) ? description : Effect.fail(SearchError.from({ _tag: 'Missing' }, 'toolbar container', { query: Formatter.format(within), candidates: [Formatter.format(Toolbar.root)] })())),
            operate: InterfaceDescription.Operation.match({
                pointer: Effect.fnUntraced(function* ({ locator, input }: typeof InterfaceDescription.Operation.cases.pointer.Type): Effect.fn.Return<typeof Action.Route.cases.source.Type, E1 | SearchError | Cause.NoSuchElementError, R1> {
                    const active = yield* Effect.fromOption(Equal.equals(locator, Toolbar.canvas) ? Option.fromUndefinedOr(canvas) : Option.none(), SearchError.from({ _tag: 'Missing' }, 'canvas', { query: Formatter.format(locator), candidates: canvas === undefined ? [] : [Formatter.format(Toolbar.canvas)] }));
                    const {
                        frame: [[left, top]],
                        transform: [a, b, c, d, tx, ty],
                    } = yield* Effect.fromOption(yield* active.view, () => new Cause.NoSuchElementError('no active document'));
                    const toDocumentPoint = ([x, y, ...rest]: (typeof Action.PointerInput.Type)['pointer']): (typeof Action.PointerInput.Type)['pointer'] => [a * (x - left) + c * (y - top) + tx, b * (x - left) + d * (y - top) + ty, ...rest];
                    return Action.Route.cases.source.make(yield* active.apply({ ...input, pointer: toDocumentPoint(input.pointer), ...UndefinedOr.map(input.path, (path) => ({ path: Array.map(path, toDocumentPoint) })) }));
                }),
                press: Effect.fnUntraced(function* ({ locator, to }: typeof InterfaceDescription.Operation.cases.press.Type): Effect.fn.Return<void, E1 | SearchError | Cause.IllegalArgumentError, R1> {
                    const [root, control, ...below] = locator;
                    const [role, key] = yield* Effect.fromOption(Equal.equals([root], Toolbar.root) ? Option.fromUndefinedOr(control) : Option.none(), SearchError.from({ _tag: 'Missing' }, 'toolbar control', { query: Formatter.format(locator) }));
                    yield* Match.value({ role, path: Array.map(below, Tuple.get(1)), to }).pipe(
                        Match.withReturnType<Effect.Effect<unknown, E1 | SearchError | Cause.IllegalArgumentError, R1>>(),
                        Match.when(
                            { role: 'choice', path: Array.isReadonlyArrayEmpty, to: Match.string },
                            ({ to: toolName }) =>
                                tools?.pipe(
                                    Effect.flatMap((declared) => lookup(declared, { subject: 'tool', name: toolName, names: ({ id, label }) => [label, id] })),
                                    Effect.flatMap(({ id }) => selectAndConfirm(id)),
                                ) ?? selectAndConfirm(toolName),
                        ),
                        Match.when({ role: 'tool', path: Array.isReadonlyArrayEmpty, to: Match.undefined }, () => selectAndConfirm(key)),
                        Match.when({ role: 'tool', path: Array.isReadonlyArrayNonEmpty }, ({ path }) =>
                            Effect.fromOption(Option.fromUndefinedOr(options), SearchError.from({ _tag: 'Missing' }, 'tool option', { query: key })).pipe(
                                Effect.tap(() =>
                                    Effect.filterOrFail(
                                        activeTool,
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
            ...UndefinedOr.map(changes, (changeStream) => ({
                pointer: Effect.map(readPointer, (firstRead) =>
                    changeStream.pipe(
                        Stream.mapEffect(() => readPointer),
                        Stream.prepend([firstRead]),
                        Stream.changesWith((last, next) => Result.isFailure(last) && Result.isFailure(next)),
                        Stream.tap((read) => Effect.ignore(Effect.fromResult(read), { log: 'Warn', message: 'pointer read failed' })),
                        Stream.filterMap(Function.identity),
                        Stream.changes,
                        Stream.drop(Result.isSuccess(firstRead) ? 1 : 0),
                    ),
                ).pipe(Stream.unwrap),
            })),
        });
    };

    merge<E2, R2, EP2, RP2>(that: InterfaceSource<E2, R2, EP2, RP2>): InterfaceSource<E | E2 | SearchError, R | R2, never, RP | RP2> {
        const sources: readonly InterfaceSource<E | E2, R | R2, EP | EP2, RP | RP2>[] = [this, that];
        const owner = Effect.fnUntraced(function* (locator: LocatorPath) {
            const root: LocatorPath = [Array.headNonEmpty(locator)];
            const rooted = yield* Effect.forEach(sources, (source) => Effect.map(source.roots, (roots) => [source, roots] as const), { concurrency: 'unbounded' });
            return yield* Array.findFirst(rooted, ([, roots]) => Array.contains(roots, root)).pipe(
                Option.map(Tuple.get(0)),
                Effect.fromOption(() => SearchError.from({ _tag: 'Missing' }, 'interface source root', { query: Formatter.format(root), candidates: rooted.flatMap(([, roots]) => roots.map((path) => Formatter.format(path))) })()),
            );
        });
        const describeAll = Effect.gen(function* () {
            const exits = yield* Effect.forEach(sources, (source) => Effect.exit(source.describe({})), { concurrency: 'unbounded' });
            yield* Exit.asVoidAll(exits);
            return InterfaceDescription.concat(Array.filterMap(exits, Exit.filterValue));
        });
        return new InterfaceSource<E | E2 | SearchError, R | R2, never, RP | RP2>({
            roots: Effect.map(Effect.forEach(sources, Struct.get('roots'), { concurrency: 'unbounded' }), Array.flatten),
            describe: ({ within }) => UndefinedOr.match(within, { onUndefined: () => describeAll, onDefined: (locator) => Effect.flatMap(owner(locator), (source) => source.describe({ within: locator })) }),
            operate: (payload) => Effect.flatMap(owner(payload.locator), (source) => source.operate(payload)),
            pointer: Stream.mergeAll(
                sources.map(({ pointer = Stream.empty }) => Stream.ignoreCause(pointer, { log: 'Error' })),
                { concurrency: 'unbounded' },
            ),
        });
    }

    protocol() {
        const { describe, operate, pointer = Stream.empty } = this;
        return {
            group: InterfaceRpcs,
            handlers: InterfaceRpcs.toLayer({ describe: Function.flow(describe, Effect.mapError(AutomationError.classify)), operate: Function.flow(operate, Effect.mapError(AutomationError.classify)) }),
            events: Stream.map(pointer, (changed) => ({ name: 'pointer' satisfies keyof typeof InterfaceDescription.fields, target: Option.none(), detail: Option.some(encodePointer(changed)) })),
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodePointer = Schema.encodeSync(InterfaceDescription.Pointer);

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceSource };
