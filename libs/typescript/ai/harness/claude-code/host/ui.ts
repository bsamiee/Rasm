import type {
    AskOptions,
    ElementName,
    EngineInterface,
    Frozen,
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
    RenderNode,
    RenderPropsOf,
    RenderSurface,
    ThemeScene,
    ThemeSetArgs,
    UiBlitArgs,
    UiFocusArgs,
    UiInputArgument,
    UiPointerInput,
    UiPressArgument,
    UiScrollArgs,
    UiSelectArgument,
} from 'claude-code';
import { Array, Data, Duration, Effect, Formatter, Function, Layer, Match, Option, PlatformError, Predicate, PubSub, Record, Ref, Result, Schema, Semaphore, Stream, Struct, SubscriptionRef, Tuple } from 'effect';
import { Element } from '#/element';
import { call } from '#/host/call';

// --- [TYPES] ---------------------------------------------------------------------------

type Failure = Error | { readonly _tag: string };
type MakeElement = { make(props: object): RenderElement }['make'];
type ElementMap = Partial<Record.ReadonlyRecord<ElementName, MakeElement>>;
type RenderNext<C extends RenderComponent> = ((e: Frozen<RenderInput<C>>) => Promise<RenderElement>) & Pick<Next, 'signal'>;
type Runner<R> = <X, Y>(effect: Effect.Effect<X, Y, R>) => Promise<X>;
type Row<C extends RenderComponent, S, R> = (e: Frozen<RenderInput<C>>, state: S, next: (rewrite?: Partial<Frozen<RenderPropsOf[C]>>) => Effect.Effect<RenderElement, PlatformError.PlatformError>) => Effect.Effect<Element<R> | RenderElement, Failure, R>;
type Render<S, R> = { readonly [C in Exclude<RenderComponent, 'Backdrop' | 'Pane'>]?: Row<C, S, R> } & {
    readonly state: Stream.Stream<S, Failure, R>;
    readonly Backdrop?: Record.ReadonlyRecord<ThemeScene['scene'], { readonly draw: Row<'Backdrop', S, R>; readonly pointer?: (e: Frozen<UiPointerInput>, state: S) => Effect.Effect<unknown, Failure, R> }>;
    readonly Pane?: Record.ReadonlyRecord<PaneOpenArgs['id'], Omit<PaneOpenArgs, 'id'> & { readonly draw: Row<'Pane', S, R>; readonly closes?: Effect.Effect<boolean, Failure, R> }>;
};
type PlacedRow = {
    readonly requestId: string;
    readonly onScreen: Partial<Record.ReadonlyRecord<RenderSurface, Option.Option<OnScreen>>>;
    readonly fullscreen: boolean;
};
interface ThemeEntry {
    readonly plugin: string;
    readonly attributes: Frozen<ThemeSetArgs>;
}
interface ThemeState {
    readonly revision: number;
    readonly over: Option.Option<ThemeEntry>;
    readonly previews: readonly ThemeEntry[];
}
type Choice<L extends string> = {
    readonly label: L;
    readonly description?: string;
    readonly preview?: string;
};
type Question<L extends string> = Required<Pick<AskOptions, 'header'>> &
    Pick<AskOptions, 'multiSelect'> & {
        readonly question: string;
        readonly options: readonly [Choice<L>, Choice<L>] | readonly [Choice<L>, Choice<L>, Choice<L>] | readonly [Choice<L>, Choice<L>, Choice<L>, Choice<L>];
    };
type Answer<L> = Data.TaggedEnum<{
    Picked: { readonly labels: Array.NonEmptyReadonlyArray<L>; readonly other: Option.Option<string>; readonly notes: Option.Option<string> };
    Other: { readonly text: string; readonly notes: Option.Option<string> };
    Noted: { readonly notes: string };
    Declined: object;
}>;
interface Answers extends Data.TaggedEnum.WithGenerics<1> {
    readonly taggedEnum: Answer<this['A']>;
}
interface UiOptions<S, R> {
    readonly render?: Render<S, R>;
    readonly band?: {
        readonly press: (key: string) => Effect.Effect<unknown, Failure, R>;
        readonly rows: Ref.Ref<Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, string>>>;
    };
    readonly observedTheme: Ref.Ref<readonly [revision: number, held: Option.Option<ThemeEntry>]>;
    readonly run: Runner<R>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PARTS = /(?<=^|, )(?:"(?:[^"\\]|\\.)*"(?=, |$)|(?:(?!, )[^])*)/gu;
const PAINT_RETRIES = 8;
const SETTLE_TIMEOUT = Duration.seconds(2);

// --- [MODELS] --------------------------------------------------------------------------

const Answer = Data.taggedEnum<Answers>();
const Answered = Schema.Struct({
    answers: Schema.Record(Schema.String, Schema.String),
    annotations: Schema.optional(Schema.Record(Schema.String, Schema.Struct({ notes: Schema.optional(Schema.String), unanswered: Schema.optional(Schema.String) }))),
});
const Quoted = Schema.fromJsonString(Schema.String);

// --- [OPERATIONS] ----------------------------------------------------------------------

const runHandler = <R, E>(run: Runner<R>, e: UiPressArgument | UiInputArgument | UiSelectArgument, handled: Effect.Effect<unknown, E, R>) =>
    run(Effect.catchCause(handled, (cause) => Effect.logWarning('element handler failed', cause).pipe(Effect.annotateLogs(Struct.pick(e, ['element', 'component', 'requestId', 'surface'])))));
const lowerElement = <R>(table: ElementMap, run: Runner<R>, node: Element<R>): RenderElement => {
    const children = node.children === undefined ? undefined : Array.ensure(node.children).map((child) => (Element.is(child) ? lowerElement(table, run, child) : child));
    const make = table[node._tag];
    if (make === undefined) {
        const nodes: RenderNode[] = (children ?? []).flatMap((child) => {
            if (Predicate.isNumber(child)) {
                return [`${child}`];
            }
            return Predicate.isString(child) || Predicate.isObject(child) ? [child] : [];
        });
        return Fragment({ children: nodes });
    }
    const fire = (e: UiInputArgument | UiSelectArgument, handled: Effect.Effect<unknown, Failure, R>) => {
        runHandler(run, e, handled).catch(Function.constVoid);
    };
    return make({
        ...Struct.omit(node, ['_tag', 'children']),
        ...(children === undefined ? {} : { children }),
        ...Match.value(node).pipe(
            Match.tags({
                Button: ({ onPress }) => ({ onPress: (e: UiPressArgument) => runHandler(run, e, onPress(e)) }),
                Markdown: ({ onLinkPress }) => (onLinkPress === undefined ? {} : { onLinkPress: (link: PressedLink, e: UiPressArgument) => runHandler(run, e, onLinkPress(link, e)) }),
                Input: ({ onInput, onSubmit }) => ({
                    ...(onInput === undefined ? {} : { onInput: (value: string, e: UiInputArgument) => fire(e, onInput(value, e)) }),
                    onSubmit: (value: string, e: UiInputArgument) => fire(e, onSubmit(value, e)),
                }),
                Select: ({ onSelect }) => ({ onSelect: (value: string, e: UiSelectArgument) => fire(e, onSelect(value, e)) }),
            }),
            Match.orElse(() => ({})),
        ),
    });
};
const updatePlacedRow = (rows: SubscriptionRef.SubscriptionRef<Record.ReadonlyRecord<string, PlacedRow>>, id: string, requestId: string, change: (row: PlacedRow) => PlacedRow = Function.identity) =>
    SubscriptionRef.update(rows, (held) => {
        const kept = Option.filter(Record.get(held, id), (row) => row.requestId === requestId);
        return Record.set(held, id, change(Option.getOrElse(kept, (): PlacedRow => ({ requestId, onScreen: {}, fullscreen: false }))));
    });
const parseAnswer = <L extends string>({ options, multiSelect }: Question<L>, text: string, notes: Option.Option<string>): Answer<L> => {
    const labels = Record.fromIterableWith(options, ({ label }): readonly [string, L] => [label, label]);
    const parts = Array.filter(multiSelect === true ? [...text.matchAll(PARTS)].map(([part]) => part) : [text], Predicate.isTruthy);
    const [picked, typed] = Array.partition(parts, (part) => {
        const direct = Record.get(labels, part);
        if (Option.isSome(direct)) {
            return Result.succeed(direct.value);
        }
        const value = (multiSelect === true ? Option.getOrUndefined(Schema.decodeOption(Quoted)(part)) : undefined) ?? part;
        const found = Record.get(labels, value);
        return Option.isSome(found) ? Result.succeed(found.value) : Result.fail(value);
    });
    if (Array.isReadonlyArrayNonEmpty(picked)) {
        return Answer.Picked({ labels: picked, other: Option.map(Option.liftPredicate(typed, Array.isReadonlyArrayNonEmpty), Array.join(', ')), notes });
    }
    if (Array.isReadonlyArrayNonEmpty(typed)) {
        return Answer.Other({ text: Array.join(typed, ', '), notes });
    }
    return Option.match(notes, { onSome: (noted) => Answer.Noted({ notes: noted }), onNone: () => Answer.Declined() });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

function makeUi<S, R>($: EngineInterface, { render: configuredRender, band, observedTheme, run }: UiOptions<S, R>) {
    const render = Option.fromUndefinedOr(configuredRender);
    const plugin = $.plugin.name;
    const latest = Ref.makeUnsafe<Option.Option<S>>(Option.none());
    const drawn = Effect.runSync(PubSub.unbounded<string>());
    const placedRows = Effect.runSync(SubscriptionRef.make<Record.ReadonlyRecord<string, PlacedRow>>({}));
    const themeState = Ref.makeUnsafe<ThemeState>({ revision: -1, over: Option.none(), previews: [] });
    const themeLock = Semaphore.withPermit(Semaphore.makeUnsafe(1));
    const invalidateRender = Effect.sync(() => $.ui.invalidate('ui.render'));
    const listPanes = call('ui.panes', plugin, () => $.ui.panes());
    const readPrompt = call('prompt.read', 'main', () => $.prompt.read());
    const paintPrompt = (box: PromptBox, runs: (box: PromptBox) => PromptDecoration[], remaining = PAINT_RETRIES): Effect.Effect<PromptPainted, PlatformError.PlatformError> =>
        call('prompt.paint', 'main', () => $.prompt.paint({ text: box.text, decorations: runs(box) })).pipe(
            Effect.filterOrElse(
                (painted) => painted.isPainted || painted.text === box.text || remaining <= 0,
                (painted) => paintPrompt(painted, runs, remaining - 1),
            ),
        );
    const syncTheme = Effect.fnUntraced(function* () {
        const [[revision, external], local] = yield* Effect.all([Ref.get(observedTheme), Ref.get(themeState)]);
        if (revision === local.revision) {
            return local;
        }
        const synced: ThemeState = { revision, over: external, previews: [] };
        yield* Ref.set(themeState, synced);
        return synced;
    });
    const setTheme = Effect.fnUntraced(
        function* (attributes: ThemeSetArgs) {
            const synced = yield* syncTheme();
            const result = yield* call('theme.set', plugin, () => $.theme.set(attributes));
            yield* Ref.set(themeState, { revision: synced.revision, over: Option.some({ plugin, attributes }), previews: [] });
            return result;
        },
        Effect.uninterruptible,
        themeLock,
    );
    const clearTheme = Effect.gen(function* () {
        const synced = yield* syncTheme();
        const result = yield* call('theme.clear', plugin, () => $.theme.clear());
        yield* Ref.set(themeState, { revision: synced.revision, over: Option.none(), previews: [] });
        return result;
    }).pipe(Effect.uninterruptible, themeLock);
    const acquirePreview = Effect.fnUntraced(
        function* (attributes: ThemeSetArgs) {
            const synced = yield* syncTheme();
            const holder = Option.filter(synced.over, (held) => held.plugin !== plugin && held.attributes.backdrop?.scene !== undefined);
            if (Option.isSome(holder)) {
                return yield* PlatformError.badArgument({ module: 'Ui', method: 'theme.preview', description: `backdrop scene held by another plugin, scene ${holder.value.attributes.backdrop?.scene}, plugin ${holder.value.plugin}` });
            }
            const entry: ThemeEntry = { plugin, attributes };
            const result = yield* call('theme.set', plugin, () => $.theme.set(attributes));
            yield* Ref.set(themeState, { ...synced, previews: Array.append(synced.previews, entry) });
            return [result, entry] as const;
        },
        Effect.uninterruptible,
        themeLock,
    );
    const releasePreview = Effect.fnUntraced(
        function* ([, entry]: readonly [unknown, ThemeEntry]) {
            const synced = yield* syncTheme();
            if (!synced.previews.includes(entry)) {
                return;
            }
            const remaining = synced.previews.filter((open) => open !== entry);
            const wasTop = Option.contains(Array.last(synced.previews), entry);
            yield* Ref.set(themeState, { ...synced, previews: remaining });
            if (wasTop) {
                const target = Option.orElse(Array.last(remaining), () => synced.over);
                yield* Option.isNone(target) ? call('theme.clear', plugin, () => $.theme.clear()) : call('theme.set', plugin, () => $.theme.set(target.value.attributes));
            }
        },
        Effect.uninterruptible,
        themeLock,
        Effect.catchCause((cause) => Effect.logWarning('theme preview restore failed', cause)),
    );
    const openPane = Effect.fnUntraced(function* (pane: PaneOpenArgs, reveal?: Omit<UiScrollArgs, 'in'>) {
        const row = yield* Effect.fromOption(
            Option.flatMap(render, (held) => Option.fromNullishOr(held.Pane?.[pane.id])),
            () => PlatformError.badArgument({ module: 'Ui', method: 'panes.open', description: `pane render row missing, pane ${pane.id}` }),
        );
        const open = call('ui.open', pane.id, () => $.ui.open({ ...Struct.omit(row, ['draw', 'closes']), ...pane }));
        if (reveal === undefined) {
            return yield* open;
        }
        const placed = Array.some(yield* listPanes, ({ id, isPlaced }) => id === pane.id && isPlaced);
        const settled = PubSub.take(yield* PubSub.subscribe(drawn)).pipe(Effect.repeat({ until: (id) => id === pane.id }), Effect.timeoutOption(SETTLE_TIMEOUT));
        const opened = yield* open;
        if (!opened.isPlaced || opened.origin !== undefined) {
            return opened;
        }
        if (!placed) {
            yield* settled;
            yield* invalidateRender;
            yield* settled;
        }
        yield* call('ui.scroll', pane.id, () => $.ui.scroll({ ...reveal, in: pane.id }), Struct.get('deny'));
        return opened;
    }, Effect.scoped);
    const ask = Effect.fnUntraced(function* <const L extends string>(question: Question<L>) {
        const input = { questions: [{ ...question, multiSelect: question.multiSelect ?? false, options: question.options.map((choice) => ({ description: '', ...choice })) }] };
        const called = yield* call('agent.call', 'AskUserQuestion', (signal) => $.agent.call({ tool: 'AskUserQuestion', input }, { signal }));
        const reply = Option.map(Schema.decodeUnknownOption(Answered)(called.result), ({ answers, annotations }) => ({ text: answers[question.question], ...annotations?.[question.question] }));
        const refusal = { module: 'agent', method: 'call' } as const;
        return yield* Match.value({ ...called, said: Option.getOrUndefined(reply) }).pipe(
            Match.whenOr({ deny: Match.string }, { said: { unanswered: Match.string } }, () => Effect.succeed(Answer.Declined<L>())),
            Match.when({ isError: true }, ({ text, result }) => PlatformError.badArgument({ ...refusal, description: text ?? Formatter.format(result) })),
            Match.when({ said: { text: Match.string } }, ({ said: { text, notes } }) => Effect.succeed(parseAnswer(question, text, Option.filter(Option.fromUndefinedOr(notes), Predicate.isTruthy)))),
            Match.when({ said: { notes: Match.string } }, ({ said: { notes } }) => Effect.succeed(notes === '' ? Answer.Declined<L>() : Answer.Noted<L>({ notes }))),
            Match.orElse(({ result }) => PlatformError.systemError({ ...refusal, _tag: 'InvalidData', pathOrDescriptor: question.question, description: 'no answer', cause: result })),
        );
    });
    const drawRow = <C extends RenderComponent>(table: ElementMap, row: Row<C, S, R> | undefined, state: S, e: Frozen<RenderInput<C>>, next: RenderNext<C>): Effect.Effect<RenderElement, PlatformError.PlatformError, R> => {
        const redraw: Parameters<Row<C, S, R>>[2] = (rewrite) => call('ui.render', e.requestId, () => next(rewrite === undefined ? e : { ...e, props: { ...e.props, ...rewrite } }));
        if (row === undefined) {
            return redraw();
        }
        return row(e, state, redraw).pipe(
            Effect.map((tree) => (Element.is(tree) ? lowerElement(table, run, tree) : tree)),
            Effect.catchCause((cause) => Effect.andThen(Effect.logWarning('component render failed', cause).pipe(Effect.annotateLogs({ component: e.component, request: e.requestId })), redraw())),
        );
    };
    const drawByComponent = <C extends RenderComponent>(table: ElementMap, held: { readonly [K in C]?: Row<K, S, R> }, state: S, component: C, e: Frozen<RenderInput<C>>, next: RenderNext<C>) => drawRow(table, held[component], state, e, next);
    const draw = Effect.fnUntraced(function* (table: ElementMap, e: Frozen<RenderInput>, next: RenderNext<RenderComponent>) {
        if (e.component === 'Placed' && e.props.plugin === plugin) {
            const { id, onScreen } = e.props;
            yield* updatePlacedRow(placedRows, id, e.requestId, (row) => ({
                ...row,
                fullscreen: e.surface === 'terminal' ? e.viewport?.isFullscreen === true : row.fullscreen,
                onScreen: onScreen === undefined ? Struct.omit(row.onScreen, [e.surface]) : { ...row.onScreen, [e.surface]: Option.fromNullOr(onScreen) },
            }));
        }
        const own = (e.component !== 'Placed' && e.component !== 'Backdrop') || e.props.plugin === plugin;
        const state = yield* Ref.get(latest);
        const announcePane = e.component === 'Pane' ? PubSub.publish(drawn, e.requestId) : Effect.void;
        if (!own || Option.isNone(render) || Option.isNone(state)) {
            return yield* call('ui.render', e.requestId, () => next(e)).pipe(Effect.ensuring(announcePane));
        }
        const held = render.value;
        return yield* Match.value(e).pipe(
            Match.discriminators('component')({
                Backdrop: (drawing) => drawRow(table, held.Backdrop?.[drawing.props.scene]?.draw, state.value, drawing, next),
                Pane: (drawing) => drawRow(table, held.Pane?.[drawing.requestId]?.draw, state.value, drawing, next),
            }),
            Match.orElse((drawing) => drawByComponent(table, held, state.value, drawing.component, drawing, next)),
            Effect.ensuring(announcePane),
        );
    });
    const drawBand = Effect.fnUntraced(function* (table: ElementMap, e: Frozen<RenderInput<'AbovePrompt'>>, next: RenderNext<'AbovePrompt'>) {
        if (band === undefined || e.props.hasSurvey) {
            return yield* call('ui.render', e.requestId, () => next(e));
        }
        const { rows, press } = band;
        const held = yield* Ref.get(rows);
        const entries = Record.toEntries(Record.fromEntries(Record.values(held).flatMap(Record.toEntries)));
        const children = entries.map(([key, label]): Element<R> => ({ _tag: 'Button', key, label, onPress: () => press(key) }));
        if (!Array.isReadonlyArrayNonEmpty(children)) {
            return yield* call('ui.render', e.requestId, () => next(e));
        }
        return lowerElement(table, run, { _tag: 'Box', flexDirection: 'column', children });
    });
    const pointer = Effect.fnUntraced(function* (e: Frozen<UiPointerInput>, next: Next<'ui.pointer'>) {
        const heard = Option.flatMap(render, (held) => Option.fromUndefinedOr(held.Backdrop?.[e.scene]?.pointer));
        const state = yield* Ref.get(latest);
        if (Option.isNone(heard) || Option.isNone(state)) {
            return yield* call('ui.pointer', e.scene, () => next(e));
        }
        yield* Effect.catchCause(heard.value(e, state.value), (cause) => Effect.logWarning('backdrop pointer handler failed', cause).pipe(Effect.annotateLogs({ scene: e.scene })));
        yield* invalidateRender;
        return yield* call('ui.pointer', e.scene, () => next(e));
    });
    const closePane = Effect.fnUntraced(function* (e: Frozen<PaneCloseInput>, next: Next<'ui.close'>) {
        const closes = Option.flatMap(render, (held) => Option.fromNullishOr(held.Pane?.[e.id]?.closes));
        if (Option.isNone(closes)) {
            return yield* call('ui.close', e.id, () => next(e));
        }
        const open = Array.some(yield* listPanes, ({ id }) => id === e.id);
        const passes = open ? yield* Effect.catchCause(closes.value, (cause) => Effect.as(Effect.logWarning('pane close handler failed', cause).pipe(Effect.annotateLogs({ pane: e.id })), true)) : true;
        return passes ? yield* call('ui.close', e.id, () => next(e)) : { value: undefined };
    });
    return {
        service: {
            draft: {
                read: readPrompt,
                fill: (args: PromptFillArgs) => call('prompt.fill', 'main', () => $.prompt.fill(args)),
                paint: (runs: (box: PromptBox) => PromptDecoration[]) => Effect.flatMap(readPrompt, (box) => paintPrompt(box, runs)),
                suggest: (args: PromptSuggestArgs) => call('prompt.suggest', 'main', () => $.prompt.suggest(args)),
            },
            panes: {
                open: openPane,
                close: (pane: PaneCloseArgs) => call('ui.close', pane.id, () => $.ui.close(pane)),
                list: listPanes,
            },
            placed: {
                place: (id: string) => call('ui.place', id, () => $.ui.place({ id })).pipe(Effect.tap(({ requestId }) => (requestId === undefined ? Effect.void : updatePlacedRow(placedRows, id, requestId)))),
                blit: (args: UiBlitArgs) => Effect.asVoid(call('ui.blit', args.key, () => $.ui.blit(args), Struct.get('deny'))),
                rows: SubscriptionRef.changes(placedRows).pipe(Stream.changes),
            },
            theme: {
                set: setTheme,
                clear: clearTheme,
                preview: (attributes: ThemeSetArgs) => Effect.acquireRelease(acquirePreview(attributes), releasePreview).pipe(Effect.map(Tuple.get(0))),
            },
            ask,
            focus: (args: UiFocusArgs) => Effect.asVoid(call('ui.focus', args.key, () => $.ui.focus(args), Struct.get('deny'))),
            scroll: (args: UiScrollArgs) => Effect.asVoid(call('ui.scroll', args.in ?? Formatter.format(args.to), () => $.ui.scroll(args), Struct.get('deny'))),
        },
        follow: Option.match(render, {
            onNone: () => Layer.empty,
            onSome: ({ state }) =>
                state.pipe(
                    Stream.changes,
                    Stream.runForEach((value) => latest.pipe(Ref.set(Option.some(value)), Effect.andThen(invalidateRender))),
                    Effect.catchCause((cause) => Effect.logWarning('render state stream failed', cause)),
                    Effect.forkScoped,
                    Effect.andThen(Effect.addFinalizer(() => latest.pipe(Ref.set(Option.none()), Effect.andThen(invalidateRender)))),
                    Layer.effectDiscard,
                ),
        }),
        draw,
        drawBand,
        pointer,
        closePane,
        compact: SubscriptionRef.update(
            placedRows,
            Record.filter((row) => row.fullscreen || Struct.keys(row.onScreen).some((surface) => surface !== 'terminal')),
        ),
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeUi };
