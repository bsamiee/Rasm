import type {
    Args,
    ElementName,
    EngineInterface,
    EventResult,
    Frozen,
    GlobNext,
    Next,
    OnScreen,
    PaneCloseArgs,
    PaneCloseInput,
    PaneOpenArgs,
    PressedLink,
    PromptBox,
    PromptDecoration,
    PromptFillArgs,
    PromptPainted,
    PromptSuggestArgs,
    RenderComponent,
    RenderElement,
    RenderInput,
    RenderSurface,
    ResolveInput,
    ThemeSetArgs,
    UiBlitArgs,
    UiInputArgument,
    UiPointerInput,
    UiPressArgument,
    UiScrollArgs,
    UiSelectArgument,
} from 'claude-code';
import { Array, Data, Effect, Function, Layer, type ManagedRuntime, Match, Option, PlatformError, Predicate, PubSub, Record, Ref, Semaphore, Stream, Struct, SubscriptionRef, Tuple } from 'effect';
import { settle } from '#/host/dispatch';
import { call } from '#/host/platform';
import { Engine } from '#/session/engine';
import type { Element, Render, Row } from '#/ui/render';
import { Panes } from '#/ui/screen';

// --- [TYPES] ---------------------------------------------------------------------------

type Make = { make(props: object): RenderElement }['make'];
type Mounted<S, R, F> = Option.Option<Render<S, R, F> & { readonly latest: Ref.Ref<Option.Option<S>>; readonly drawn: PubSub.PubSub<string> }>;
type Drawn<C extends RenderComponent> = ((e: Frozen<RenderInput<C>>) => Promise<RenderElement>) & Pick<Next, 'signal'>;
interface PlacedRow {
    readonly requestId: string;
    readonly onScreen: Partial<Record.ReadonlyRecord<RenderSurface, Option.Option<OnScreen>>>;
    readonly fullscreen: boolean;
}
interface Shown {
    readonly plugin: string;
    readonly attributes: Frozen<ThemeSetArgs>;
}
type Standing = Data.TaggedEnum<{
    Set: Shown;
    Preview: { readonly previews: Array.NonEmptyReadonlyArray<Shown>; readonly over: Option.Option<Shown> };
}>;

// --- [MODELS] --------------------------------------------------------------------------

const Standing = Data.taggedEnum<Standing>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = <R, E, F>(runtime: () => ManagedRuntime.ManagedRuntime<R, E>, e: UiPressArgument | UiInputArgument | UiSelectArgument, handled: Effect.Effect<unknown, F, R>) =>
    runtime().runPromise(Effect.catchCause(handled, (cause) => Effect.logWarning('handler failed', cause).pipe(Effect.annotateLogs(Struct.omit(e, ['element'])))));
const lower = <R, E, F>(table: Partial<Record.ReadonlyRecord<ElementName, Make>>, runtime: () => ManagedRuntime.ManagedRuntime<R, E>, node: Element<R, F>): RenderElement =>
    (table[node._tag] ?? Function.identity<Make>(Fragment))({
        ...Struct.omit(node, ['_tag', 'children']),
        ...(node.children === undefined ? {} : { children: Array.ensure(node.children).map((child) => (Predicate.hasProperty(child, '_tag') ? lower(table, runtime, child) : child)) }),
        ...Match.value(node).pipe(
            Match.tags({
                Button: ({ onPress }) => ({ onPress: (e: UiPressArgument) => run(runtime, e, onPress(e)) }),
                Markdown: ({ onLinkPress }) => (onLinkPress === undefined ? {} : { onLinkPress: (link: PressedLink, e: UiPressArgument) => run(runtime, e, onLinkPress(link, e)) }),
                Input: ({ onInput, onSubmit }) => ({ ...(onInput === undefined ? {} : { onInput: (value: string, e: UiInputArgument) => run(runtime, e, onInput(value, e)) }), onSubmit: (value: string, e: UiInputArgument) => run(runtime, e, onSubmit(value, e)) }),
                Select: ({ onSelect }) => ({ onSelect: (value: string, e: UiSelectArgument) => run(runtime, e, onSelect(value, e)) }),
            }),
            Match.orElse(() => ({})),
        ),
    });
const invalidate = Engine.use((engine) => engine.invalidate('ui.render'));
const follow = <S, R, F>(table: Mounted<S, R, F>) =>
    Option.match(table, {
        onNone: () => Layer.empty,
        onSome: ({ latest, state }) =>
            state.pipe(
                Stream.changes,
                Stream.runForEach((value) => Effect.andThen(Ref.set(latest, Option.some(value)), invalidate)),
                Effect.catchCause((cause) => Effect.logWarning('state failed', cause)),
                Effect.forkScoped,
                Effect.andThen(Effect.addFinalizer(() => Effect.andThen(Ref.set(latest, Option.none()), invalidate))),
                Layer.effectDiscard,
            ),
    });
const pointer = <S, R, E, F>(table: Mounted<S, R, F>, e: Frozen<UiPointerInput>, next: Next<'ui.pointer'>, runtime: () => ManagedRuntime.ManagedRuntime<NoInfer<R> | Engine, E>) =>
    Option.match(
        Option.flatMap(table, (held) => Option.all({ heard: Option.fromUndefinedOr(held.Backdrop?.[e.scene]?.pointer), state: Ref.getUnsafe(held.latest) })),
        {
            onNone: () => next(e),
            onSome: ({ heard, state }) =>
                settle(
                    runtime(),
                    heard(e, state).pipe(
                        Effect.catchCause((cause) => Effect.logWarning('pointer failed', cause).pipe(Effect.annotateLogs({ scene: e.scene }))),
                        Effect.andThen(invalidate),
                        Effect.andThen(call('ui.pointer', e.scene, () => next(e))),
                    ),
                    next.signal,
                ),
        },
    );
const closePane = <S, R, E, F>(rows: NonNullable<Render<S, R, F>['Pane']>, e: Frozen<PaneCloseInput>, next: Next<'ui.close'>, runtime: () => ManagedRuntime.ManagedRuntime<NoInfer<R> | Panes, E>) =>
    Option.match(Option.flatMapNullishOr(Record.get(rows, e.id), Struct.get('closes')), {
        onNone: () => next(e),
        onSome: (closes) =>
            settle(
                runtime(),
                Panes.use(({ list }) => list).pipe(
                    Effect.flatMap((held) => (Array.some(held, ({ id }) => id === e.id) ? Effect.catchCause(closes, (cause) => Effect.as(Effect.logWarning('close failed', cause).pipe(Effect.annotateLogs({ pane: e.id })), true)) : Effect.succeed(true))),
                    Effect.flatMap((passes) => (passes ? call('ui.close', e.id, () => next(e)) : Effect.succeed<EventResult<'ui.close'>>({ value: undefined }))),
                ),
                next.signal,
            ),
    });
const stand = (rows: SubscriptionRef.SubscriptionRef<Record.ReadonlyRecord<string, PlacedRow>>, id: string, requestId: string, change: (row: PlacedRow) => PlacedRow = Function.identity) =>
    SubscriptionRef.update(rows, (held) => {
        const kept = Option.filter(Record.get(held, id), (row) => row.requestId === requestId);
        return Record.set(held, id, change(Option.getOrElse(kept, (): PlacedRow => ({ requestId, onScreen: {}, fullscreen: false }))));
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

function draw<R, E, F>($: EngineInterface, e: ResolveInput, element: Element<R, F>, runtime: () => ManagedRuntime.ManagedRuntime<R, E>) {
    return lower($.ui.resolve(e), runtime, element);
}

function drawRow<C extends RenderComponent, S, R, E, F>($: EngineInterface, row: Row<C, S, R, F> | undefined, state: S, e: Frozen<RenderInput<C>>, next: Drawn<C>, runtime: () => ManagedRuntime.ManagedRuntime<R, E>) {
    const redraw: Parameters<Row<C, S, R, F>>[2] = (rewrite) => call('ui.render', e.requestId, () => next(rewrite === undefined ? e : { ...e, props: { ...e.props, ...rewrite } }));
    return Option.match(Option.fromUndefinedOr(row), {
        onNone: () => next(e),
        onSome: (answer) =>
            settle(
                runtime(),
                answer(e, state, redraw).pipe(
                    Effect.map((tree) => (Predicate.hasProperty(tree, '_tag') ? draw($, e, tree, runtime) : tree)),
                    Effect.catchCause((cause) => Effect.andThen(Effect.logWarning('draw failed', cause).pipe(Effect.annotateLogs({ component: e.component, request: e.requestId })), redraw())),
                ),
                next.signal,
            ),
    });
}

function drawByComponent<C extends RenderComponent, S, R, E, F>($: EngineInterface, table: { readonly [K in C]?: Row<K, S, R, F> }, state: S, component: C, e: Frozen<RenderInput<C>>, next: Drawn<C>, runtime: () => ManagedRuntime.ManagedRuntime<R, E>) {
    return drawRow($, table[component], state, e, next, runtime);
}

function drawComponent<S, R, E, F>($: EngineInterface, table: Mounted<S, R, F>, e: Frozen<RenderInput>, next: Drawn<RenderComponent>, runtime: () => ManagedRuntime.ManagedRuntime<R, E>) {
    runtime();
    return Option.match(
        table.pipe(
            Option.filter(() => !Predicate.hasProperty(e.props, 'plugin') || e.props.plugin === $.plugin.name),
            Option.flatMap((held) => Option.map(Ref.getUnsafe(held.latest), (state) => ({ held, state }))),
        ),
        {
            onNone: () => next(e),
            onSome: ({ held, state }) =>
                Match.value(e).pipe(
                    Match.discriminators('component')({
                        Backdrop: (drawing) => drawRow($, held.Backdrop?.[drawing.props.scene]?.draw, state, drawing, next, runtime),
                        Pane: (drawing) =>
                            drawRow($, held.Pane?.[drawing.requestId]?.draw, state, drawing, next, runtime).finally(() => {
                                PubSub.publishUnsafe(held.drawn, drawing.requestId);
                            }),
                    }),
                    Match.orElse((drawing) => drawByComponent($, held, state, drawing.component, drawing, next, runtime)),
                ),
        },
    );
}

function record($: EngineInterface, rows: SubscriptionRef.SubscriptionRef<Record.ReadonlyRecord<string, PlacedRow>>, e: Frozen<RenderInput<'Placed'>>) {
    const { id, plugin, onScreen } = e.props;
    stand(rows, id, e.requestId, (row) => ({
        ...row,
        fullscreen: e.surface === 'terminal' ? e.viewport?.isFullscreen === true : row.fullscreen,
        onScreen: onScreen === undefined ? Struct.omit(row.onScreen, [e.surface]) : { ...row.onScreen, [e.surface]: Option.fromNullOr(onScreen) },
    })).pipe(Effect.when(Effect.succeed(plugin === $.plugin.name)), Effect.runSync);
}

function observe($: EngineInterface, standing: Ref.Ref<Option.Option<Standing>>, e: Frozen<Args<'theme.set' | 'theme.clear'>>, next: GlobNext<'theme.*'>) {
    const { plugin } = next.origin;
    return plugin === $.plugin.name ? next(e) : next(e).then((answer) => (answer.deny === undefined ? Effect.runSync(Effect.as(Ref.set(standing, next.is('theme.set', e) ? Option.some(Standing.Set({ plugin, attributes: e })) : Option.none()), answer)) : answer));
}

function makeDraft($: EngineInterface) {
    const read = call('prompt.read', 'main', () => $.prompt.read());
    const paint = (box: PromptBox, runs: (box: PromptBox) => PromptDecoration[]): Effect.Effect<PromptPainted, PlatformError.PlatformError> =>
        call('prompt.paint', 'main', () => $.prompt.paint({ text: box.text, decorations: runs(box) })).pipe(
            Effect.filterOrElse(
                (painted) => painted.isPainted || painted.text === box.text,
                (painted) => paint(painted, runs),
            ),
        );
    return {
        read,
        fill: (args: PromptFillArgs) => call('prompt.fill', 'main', () => $.prompt.fill(args)),
        paint: (runs: (box: PromptBox) => PromptDecoration[]) => Effect.flatMap(read, (box) => paint(box, runs)),
        suggest: (args: PromptSuggestArgs) => call('prompt.suggest', 'main', () => $.prompt.suggest(args)),
    };
}

function makePanes<S, R, F>($: EngineInterface, table: Mounted<S, R, F>) {
    const list = call('ui.panes', $.plugin.name, () => $.ui.panes());
    return {
        open: Effect.fnUntraced(function* (pane: PaneOpenArgs, reveal?: Omit<UiScrollArgs, 'in'>) {
            const { row, drawn } = yield* Effect.fromOption(
                Option.flatMap(table, (held) => Option.all({ row: Option.fromNullishOr(held.Pane?.[pane.id]), drawn: Option.some(held.drawn) })),
                () => PlatformError.badArgument({ module: 'Panes', method: 'open', description: `no render row, pane ${pane.id}` }),
            );
            const open = call('ui.open', pane.id, () => $.ui.open({ ...Struct.omit(row, ['draw', 'closes']), ...pane }));
            if (reveal === undefined) {
                return yield* open;
            }
            const placed = Array.some(yield* list, ({ id, isPlaced }) => id === pane.id && isPlaced);
            const settled = PubSub.take(yield* PubSub.subscribe(drawn)).pipe(Effect.repeat({ until: (id) => id === pane.id }));
            const opened = yield* open;
            yield* Effect.when(settled.pipe(Effect.andThen(Effect.sync(() => $.ui.invalidate('ui.render'))), Effect.andThen(settled)), Effect.succeed(opened.isPlaced && !placed));
            yield* Effect.when(
                call(
                    'ui.scroll',
                    pane.id,
                    () => $.ui.scroll({ ...reveal, in: pane.id }),
                    ({ deny }) => deny,
                ),
                Effect.succeed(opened.isPlaced),
            );
            return opened;
        }, Effect.scoped),
        close: (pane: PaneCloseArgs) => call('ui.close', pane.id, () => $.ui.close(pane)),
        list,
    };
}

function makePlaced($: EngineInterface, rows: SubscriptionRef.SubscriptionRef<Record.ReadonlyRecord<string, PlacedRow>>) {
    return {
        place: (id: string) => call('ui.place', id, () => $.ui.place({ id })).pipe(Effect.tap(({ requestId }) => (requestId === undefined ? Effect.void : stand(rows, id, requestId)))),
        blit: (args: UiBlitArgs) => Effect.asVoid(call('ui.blit', args.key, () => $.ui.blit(args), Struct.get('deny'))),
        rows: SubscriptionRef.changes(rows),
    };
}

function makeTheme($: EngineInterface, standing: Ref.Ref<Option.Option<Standing>>) {
    const plugin = $.plugin.name;
    const locked = Semaphore.withPermit(Semaphore.makeUnsafe(1));
    const show = (held: Option.Option<Standing>) =>
        Option.match(held, {
            onNone: () => call('theme.clear', plugin, () => $.theme.clear()),
            onSome: (stands) => call('theme.set', plugin, () => $.theme.set(Standing.$match(stands, { Set: Struct.get('attributes'), Preview: ({ previews }) => Array.lastNonEmpty(previews).attributes }))),
        }).pipe(Effect.tap(Ref.set(standing, held)));
    return {
        set: (attributes: ThemeSetArgs) => Option.some(Standing.Set({ plugin, attributes })).pipe(show, locked),
        clear: Option.none().pipe(show, locked),
        preview: (attributes: ThemeSetArgs) =>
            Effect.acquireRelease(
                locked(
                    Effect.gen(function* () {
                        const current = yield* Ref.get(standing);
                        const over = Option.flatMap(current, Standing.$match({ Set: Option.some<Shown>, Preview: Struct.get('over') }));
                        yield* Option.match(
                            Option.filter(over, (held) => held.plugin !== plugin && held.attributes.backdrop?.scene !== undefined),
                            { onNone: () => Effect.void, onSome: (held) => PlatformError.badArgument({ module: 'Theme', method: 'preview', description: `scene held, scene ${held.attributes.backdrop?.scene}, plugin ${held.plugin}` }) },
                        );
                        const held: Shown = { plugin, attributes };
                        const previews = Option.match(Option.filter(current, Standing.$is('Preview')), { onNone: () => Array.of(held), onSome: (open) => Array.append(open.previews, held) });
                        return [yield* show(Option.some(Standing.Preview({ previews, over }))), held] as const;
                    }),
                ),
                ([, held]) =>
                    Ref.get(standing).pipe(
                        Effect.map(Option.filter(Standing.$is('Preview'))),
                        Effect.map(Option.filter(({ previews }) => previews.includes(held))),
                        Effect.flatMap(
                            Option.match({
                                onNone: () => Effect.void,
                                onSome: ({ previews, over }) => {
                                    const left = previews.filter((open) => open !== held);
                                    const next = Array.isReadonlyArrayNonEmpty(left) ? Option.some(Standing.Preview({ previews: left, over })) : Option.map(over, Standing.Set);
                                    return Array.lastNonEmpty(previews) === held ? show(next) : Ref.set(standing, next);
                                },
                            }),
                        ),
                        locked,
                        Effect.catchCause((cause) => Effect.logWarning('preview restore failed', cause)),
                    ),
            ).pipe(Effect.map(Tuple.get(0))),
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { closePane, draw, drawComponent, follow, type Mounted, makeDraft, makePanes, makePlaced, makeTheme, observe, type PlacedRow, pointer, record };
