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
import { Array, Data, Effect, Formatter, Function, Layer, Match, MutableRef, Option, Predicate, PubSub, Record, Ref, Result, Schema, Semaphore, Stream, Struct, SubscriptionRef } from 'effect';
import { HarnessError } from '#/errors';
import { HostCall } from '#/host/call';
import type { Element } from '#/session/element';

// --- [TYPES] ---------------------------------------------------------------------------

type Failure = Error | { readonly _tag: string };
type RenderNext<C extends RenderComponent> = ((e: Frozen<RenderInput<C>>) => Promise<RenderElement>) & Pick<Next, 'signal'>;
type Runner<R> = <X, Y>(effect: Effect.Effect<X, Y, R>) => Promise<X>;
type Row<C extends RenderComponent, S, R> = (e: Frozen<RenderInput<C>>, state: S, next: (rewrite?: Partial<Frozen<RenderPropsOf[C]>>) => Effect.Effect<RenderElement, HarnessError>) => Effect.Effect<Element<R> | RenderElement, Failure, R>;
type Render<S, R> = { readonly [C in Exclude<RenderComponent, 'Backdrop' | 'Pane'>]?: Row<C, S, R> } & {
    readonly state: Stream.Stream<S, Failure, R>;
    readonly Backdrop?: Record.ReadonlyRecord<ThemeScene['scene'], { readonly draw: Row<'Backdrop', S, R>; readonly pointer?: (e: Frozen<UiPointerInput>, state: S) => Effect.Effect<unknown, Failure, R> }>;
    readonly Pane?: Record.ReadonlyRecord<PaneOpenArgs['id'], Omit<PaneOpenArgs, 'id'> & { readonly draw: Row<'Pane', S, R>; readonly closes?: Effect.Effect<boolean, Failure, R> }>;
};
type PlacedRow = { readonly requestId: string; readonly onScreen: Partial<Record.ReadonlyRecord<RenderSurface, Option.Option<OnScreen>>>; readonly fullscreen: boolean };
type ThemeEntry = { readonly plugin: string; readonly attributes: Frozen<ThemeSetArgs> };
type ThemeObservation = readonly [revision: number, held: Option.Option<ThemeEntry>];
type ThemeState = { readonly revision: number; readonly over: Option.Option<ThemeEntry>; readonly previews: readonly ThemeEntry[] };
type Choice<L extends string> = { readonly label: L; readonly description?: string; readonly preview?: string };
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
    readonly band?: { readonly press: (key: string) => Effect.Effect<unknown, Failure, R>; readonly rows: Ref.Ref<Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, string>>> };
    readonly observedTheme: MutableRef.MutableRef<ThemeObservation>;
    readonly run: Runner<R>;
}
type UiInstance<S, R> = Effect.Success<ReturnType<typeof makeUi<S, R>>>;
interface makeUi<S = never, R = never> {
    readonly Instance: UiInstance<S, R>;
    readonly Service: UiInstance<S, R>['service'];
    readonly Band: Pick<NonNullable<UiOptions<S, R>['band']>, 'press'>;
    readonly Render: Render<S, R>;
    readonly ThemeObservation: ThemeObservation;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PARTS = /(?<=^|, )(?:"(?:[^"\\]|\\.)*"(?=, |$)|(?:(?!, )[^])*)/gu;

// --- [MODELS] --------------------------------------------------------------------------

const Answer = Data.taggedEnum<Answers>();
class Answered extends Schema.Opaque<Answered>()(
    Schema.Struct({
        answers: Schema.Record(Schema.String, Schema.String),
        annotations: Schema.optional(Schema.Record(Schema.String, Schema.Struct({ notes: Schema.optional(Schema.String), unanswered: Schema.optional(Schema.String) }))),
    }),
) {}
const decodeQuoted = Schema.decodeOption(Schema.fromJsonString(Schema.String));
const decodeAnswered = Schema.decodeUnknownOption(Answered);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isElement = <T>(value: T): value is Extract<T, Element<unknown>> => Predicate.isReadonlyObject(value) && Predicate.hasProperty(value, '_tag') && Predicate.isString(value._tag) && !Predicate.hasProperty(value, 'type');
const runHandler = <R, E>(run: Runner<R>, e: UiPressArgument | UiInputArgument | UiSelectArgument, handled: Effect.Effect<unknown, E, R>) =>
    run(Effect.catchCause(handled, (cause) => Effect.logWarning('element handler failed', cause).pipe(Effect.annotateLogs(Struct.pick(e, ['element', 'component', 'requestId', 'surface'])))));
const lowerElement = <R>(table: Partial<Record.ReadonlyRecord<ElementName, { make(props: object): RenderElement }['make']>>, run: Runner<R>, node: Element<R>): RenderElement => {
    const children = node.children === undefined ? undefined : Array.ensure(node.children).map((child) => (isElement(child) ? lowerElement(table, run, child) : child));
    const build = table[node._tag];
    const fire = (e: UiInputArgument | UiSelectArgument, handled: Effect.Effect<unknown, Failure, R>) => {
        runHandler(run, e, handled).catch(Function.constVoid);
    };
    return build === undefined
        ? Fragment({
              children: (children ?? []).flatMap((child) =>
                  Match.value(child).pipe(
                      Match.when(Match.number, (n) => [`${n}`]),
                      Match.whenOr(Match.string, Predicate.isObject, (item): readonly RenderNode[] => [item]),
                      Match.orElse(Array.empty<RenderNode>),
                  ),
              ),
          })
        : build({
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

// --- [COMPOSITION] ---------------------------------------------------------------------

function makeUi<S, R>($: EngineInterface, options: UiOptions<S, R>) {
    return Effect.gen(function* () {
        const { band, observedTheme, run } = options;
        const render = Option.fromUndefinedOr(options.render);
        const plugin = $.plugin.name;
        const latest = yield* Ref.make<Option.Option<S>>(Option.none());
        const drawn = yield* PubSub.unbounded<string>();
        const placedRows = yield* SubscriptionRef.make<Record.ReadonlyRecord<string, PlacedRow>>({});
        const updatePlacedRow = (id: string, requestId: string, change: (row: PlacedRow) => PlacedRow = Function.identity) =>
            SubscriptionRef.update(placedRows, (held) => {
                const kept = Option.filter(Record.get(held, id), (row) => row.requestId === requestId);
                return Record.set(held, id, change(Option.getOrElse(kept, (): PlacedRow => ({ requestId, onScreen: {}, fullscreen: false }))));
            });
        const themeState = yield* Ref.make<ThemeState>({ revision: -1, over: Option.none(), previews: [] });
        const themeLock = Semaphore.withPermit(yield* Semaphore.make(1));
        const invalidateRender = Effect.sync(() => $.ui.invalidate('ui.render'));
        const listPanes = HostCall.engine('ui.panes', plugin, () => $.ui.panes());
        const readPrompt = HostCall.engine('prompt.read', 'main', () => $.prompt.read());
        const paintPrompt = (box: PromptBox, runs: (box: PromptBox) => PromptDecoration[], remaining = 8): Effect.Effect<PromptPainted, HarnessError> =>
            HostCall.engine('prompt.paint', 'main', () => $.prompt.paint({ text: box.text, decorations: runs(box) })).pipe(
                Effect.filterOrElse(
                    (painted) => painted.isPainted || painted.text === box.text || remaining <= 0,
                    (painted) => paintPrompt(painted, runs, remaining - 1),
                ),
            );
        const syncTheme = Effect.fnUntraced(function* () {
            const [revision, external] = MutableRef.get(observedTheme);
            const local = yield* Ref.get(themeState);
            const synced: ThemeState = { revision, over: external, previews: [] };
            return revision === local.revision ? local : yield* themeState.pipe(Ref.set(synced), Effect.as(synced));
        });
        const withTheme = <A>(runTheme: (synced: ThemeState) => Effect.Effect<readonly [A, ThemeState], HarnessError>) => Effect.flatMap(syncTheme(), (synced) => Effect.flatMap(runTheme(synced), ([result, next]) => themeState.pipe(Ref.set(next), Effect.as(result)))).pipe(Effect.uninterruptible, themeLock);
        const ask = Effect.fnUntraced(function* <const L extends string>(
            question: Required<Pick<AskOptions, 'header'>> &
                Pick<AskOptions, 'multiSelect'> & {
                    readonly question: string;
                    readonly options: readonly [Choice<L>, Choice<L>] | readonly [Choice<L>, Choice<L>, Choice<L>] | readonly [Choice<L>, Choice<L>, Choice<L>, Choice<L>];
                },
        ) {
            const input = { questions: [{ ...question, multiSelect: question.multiSelect ?? false, options: question.options.map((choice) => ({ description: '', ...choice })) }] };
            const called = yield* HostCall.engine('agent.call', 'AskUserQuestion', (signal) => $.agent.call({ tool: 'AskUserQuestion', input }, { signal }));
            const reply = Option.map(decodeAnswered(called.result), ({ answers, annotations }) => ({ text: answers[question.question], ...annotations?.[question.question] }));
            return yield* Match.value({ ...called, said: Option.getOrUndefined(reply) }).pipe(
                Match.whenOr({ deny: Match.string }, { said: { unanswered: Match.string } }, () => Effect.succeed(Answer.Declined<L>())),
                Match.when({ isError: true }, ({ text, result }) => HarnessError.of({ _tag: 'Refused', event: 'agent.call', detail: text ?? Formatter.format(result) }, 'AskUserQuestion', result)),
                Match.when({ said: { text: Match.string } }, ({ said: { text, notes: annotation } }) => {
                    const { multiSelect } = question;
                    const notes = Option.filter(Option.fromUndefinedOr(annotation), Predicate.isTruthy);
                    const labels = Record.fromIterableWith(question.options, ({ label }): readonly [string, L] => [label, label]);
                    const parts = Array.filter(multiSelect === true ? [...text.matchAll(PARTS)].map(([part]) => part) : [text], Predicate.isTruthy);
                    const [picked, typed] = Array.partition(parts, (part) =>
                        Option.match(Record.get(labels, part), {
                            onSome: Result.succeed,
                            onNone: () => {
                                const value = multiSelect === true ? Option.getOrElse(decodeQuoted(part), () => part) : part;
                                return Result.fromOption(Record.get(labels, value), () => value);
                            },
                        }),
                    );
                    return Effect.succeed(
                        Array.match(picked, {
                            onNonEmpty: (matched) => Answer.Picked({ labels: matched, other: Option.map(Option.liftPredicate(typed, Array.isReadonlyArrayNonEmpty), Array.join(', ')), notes }),
                            onEmpty: () =>
                                Array.match(typed, {
                                    onNonEmpty: (other) => Answer.Other({ text: Array.join(other, ', '), notes }),
                                    onEmpty: () => Option.match(notes, { onSome: (noted) => Answer.Noted({ notes: noted }), onNone: () => Answer.Declined() }),
                                }),
                        }),
                    );
                }),
                Match.when({ said: { notes: Match.string } }, ({ said: { notes } }) => Effect.succeed(notes === '' ? Answer.Declined<L>() : Answer.Noted<L>({ notes }))),
                Match.orElse(({ result }) => HarnessError.of({ _tag: 'InvalidReply', detail: 'no answer' }, question.question, result)),
            );
        });
        return {
            service: {
                draft: {
                    read: readPrompt,
                    fill: (args: PromptFillArgs) => HostCall.engine('prompt.fill', 'main', () => $.prompt.fill(args)),
                    paint: (runs: (box: PromptBox) => PromptDecoration[]) => Effect.flatMap(readPrompt, (box) => paintPrompt(box, runs)),
                    suggest: (args: PromptSuggestArgs) => HostCall.engine('prompt.suggest', 'main', () => $.prompt.suggest(args)),
                },
                panes: {
                    open: Effect.fnUntraced(function* (pane: PaneOpenArgs, reveal?: Omit<UiScrollArgs, 'in'>) {
                        const row = yield* Effect.fromOption(
                            Option.flatMap(render, (held) => Option.fromNullishOr(held.Pane?.[pane.id])),
                            () => HarnessError.of({ _tag: 'Unconfigured' }, `pane ${pane.id}`),
                        );
                        const open = HostCall.engine('ui.open', pane.id, () => $.ui.open({ ...Struct.omit(row, ['draw', 'closes']), ...pane }));
                        return yield* reveal === undefined
                            ? open
                            : Effect.gen(function* () {
                                  const placed = Array.some(yield* listPanes, ({ id, isPlaced }) => id === pane.id && isPlaced);
                                  const settled = PubSub.take(yield* PubSub.subscribe(drawn)).pipe(Effect.repeat({ until: (id) => id === pane.id }));
                                  return yield* open.pipe(
                                      Effect.filterOrElse(
                                          (opened) => !opened.isPlaced || opened.origin !== undefined,
                                          (opened) => (placed ? Effect.void : settled.pipe(Effect.andThen(invalidateRender), Effect.andThen(settled))).pipe(Effect.andThen(HostCall.engine('ui.scroll', pane.id, { run: () => $.ui.scroll({ ...reveal, in: pane.id }), refusal: Struct.get('deny') })), Effect.as(opened)),
                                      ),
                                  );
                              });
                    }, Effect.scoped),
                    close: (pane: PaneCloseArgs) => HostCall.engine('ui.close', pane.id, () => $.ui.close(pane)),
                    list: listPanes,
                },
                placed: {
                    place: (id: string) =>
                        HostCall.engine('ui.place', id, () => $.ui.place({ id })).pipe(
                            Effect.tap(({ requestId }) =>
                                Option.fromUndefinedOr(requestId).pipe(
                                    Option.map((held) => updatePlacedRow(id, held)),
                                    Effect.transposeOption,
                                ),
                            ),
                        ),
                    blit: (args: UiBlitArgs) => Effect.asVoid(HostCall.engine('ui.blit', args.key, { run: () => $.ui.blit(args), refusal: Struct.get('deny') })),
                    rows: SubscriptionRef.changes(placedRows).pipe(Stream.changes),
                },
                theme: {
                    set: (attributes: ThemeSetArgs) =>
                        withTheme((synced) =>
                            Effect.map(
                                HostCall.engine('theme.set', plugin, () => $.theme.set(attributes)),
                                (result) => [result, { revision: synced.revision, over: Option.some({ plugin, attributes }), previews: [] }] as const,
                            ),
                        ),
                    clear: withTheme((synced) =>
                        Effect.map(
                            HostCall.engine('theme.clear', plugin, () => $.theme.clear()),
                            (result) => [result, { revision: synced.revision, over: Option.none(), previews: [] }] as const,
                        ),
                    ),
                    preview: Effect.fnUntraced(function* (attributes: ThemeSetArgs) {
                        const entry: ThemeEntry = { plugin, attributes };
                        return yield* Effect.acquireRelease(
                            withTheme((synced) =>
                                synced.over.pipe(
                                    Option.filter((held) => held.plugin !== plugin && held.attributes.backdrop?.scene !== undefined),
                                    Option.match({
                                        onSome: (held) => HarnessError.of({ _tag: 'Conflict', owner: held.plugin }, `backdrop scene ${held.attributes.backdrop?.scene ?? ''}`, held),
                                        onNone: () =>
                                            Effect.map(
                                                HostCall.engine('theme.set', plugin, () => $.theme.set(attributes)),
                                                (result) => [result, { ...synced, previews: Array.append(synced.previews, entry) }] as const,
                                            ),
                                    }),
                                ),
                            ),
                            Effect.fnUntraced(
                                function* () {
                                    const synced = yield* syncTheme();
                                    const remaining = synced.previews.filter((open) => open !== entry);
                                    const restore = Array.last(remaining).pipe(
                                        Option.orElse(() => synced.over),
                                        Option.match({ onNone: () => HostCall.engine('theme.clear', plugin, () => $.theme.clear()), onSome: (held) => HostCall.engine('theme.set', plugin, () => $.theme.set(held.attributes)) }),
                                    );
                                    yield* Ref.set(themeState, { ...synced, previews: remaining }).pipe(Effect.andThen(Array.last(synced.previews).pipe(Option.contains(entry)) ? restore : Effect.void));
                                },
                                Effect.uninterruptible,
                                themeLock,
                                Effect.catchCause((cause) => Effect.logWarning('theme preview restore failed', cause)),
                            ),
                        );
                    }),
                },
                ask,
                focus: (args: UiFocusArgs) => Effect.asVoid(HostCall.engine('ui.focus', args.key, { run: () => $.ui.focus(args), refusal: Struct.get('deny') })),
                scroll: (args: UiScrollArgs) => Effect.asVoid(HostCall.engine('ui.scroll', args.in ?? Formatter.format(args.to), { run: () => $.ui.scroll(args), refusal: Struct.get('deny') })),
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
            draw: Effect.fnUntraced(function* (e: Frozen<RenderInput>, next: RenderNext<RenderComponent>) {
                yield* Match.value(e).pipe(
                    Match.when({ component: 'Placed', props: { plugin } }, (placed) =>
                        updatePlacedRow(placed.props.id, placed.requestId, (row) => ({
                            ...row,
                            fullscreen: placed.surface === 'terminal' ? placed.viewport?.isFullscreen === true : row.fullscreen,
                            onScreen: placed.props.onScreen === undefined ? Struct.omit(row.onScreen, [placed.surface]) : { ...row.onScreen, [placed.surface]: Option.fromNullOr(placed.props.onScreen) },
                        })),
                    ),
                    Match.option,
                    Effect.transposeOption,
                );
                const own = (e.component !== 'Placed' && e.component !== 'Backdrop') || e.props.plugin === plugin;
                const active = own ? Option.all([render, yield* Ref.get(latest)]) : Option.none();
                const announcePane = e.component === 'Pane' ? PubSub.publish(drawn, e.requestId) : Effect.void;
                return yield* Option.match(active, {
                    onNone: () => HostCall.engine('ui.render', e.requestId, () => next(e)),
                    onSome: ([held, state]) => {
                        const drawRow = <C extends RenderComponent>(row: { readonly [K in C]?: Row<K, S, R> }[C], drawing: Frozen<RenderInput<C>>, onward: RenderNext<C>): Effect.Effect<RenderElement, HarnessError, R> => {
                            const redraw: Parameters<Row<C, S, R>>[2] = (rewrite) => HostCall.engine('ui.render', drawing.requestId, () => onward(rewrite === undefined ? drawing : { ...drawing, props: { ...drawing.props, ...rewrite } }));
                            return row === undefined
                                ? redraw()
                                : row(drawing, state, redraw).pipe(
                                      Effect.map((tree) => (isElement(tree) ? lowerElement($.ui.resolve(e), run, tree) : tree)),
                                      Effect.catchCause((cause) => Effect.andThen(Effect.logWarning('component render failed', cause).pipe(Effect.annotateLogs({ component: drawing.component, request: drawing.requestId })), redraw())),
                                  );
                        };
                        return Match.value(e).pipe(
                            Match.discriminators('component')({
                                Backdrop: (drawing) => drawRow(held.Backdrop?.[drawing.props.scene]?.draw, drawing, next),
                                Pane: (drawing) => drawRow(held.Pane?.[drawing.requestId]?.draw, drawing, next),
                            }),
                            Match.orElse((drawing) => drawRow(held[drawing.component], drawing, next)),
                        );
                    },
                }).pipe(Effect.ensuring(announcePane));
            }),
            drawBand: Effect.fnUntraced(function* (e: Frozen<RenderInput<'AbovePrompt'>>, next: RenderNext<'AbovePrompt'>) {
                const fallback = () => HostCall.engine('ui.render', e.requestId, () => next(e));
                return yield* band === undefined || e.props.hasSurvey
                    ? fallback()
                    : band.rows.pipe(
                          Ref.get,
                          Effect.flatMap((held) =>
                              Array.match(
                                  Record.toEntries(Record.fromEntries(Record.values(held).flatMap(Record.toEntries))).map(([key, label]): Element<R> => ({ _tag: 'Button', key, label, onPress: () => band.press(key) })),
                                  { onEmpty: fallback, onNonEmpty: (children) => Effect.succeed(lowerElement($.ui.resolve(e), run, { _tag: 'Box', flexDirection: 'column', children })) },
                              ),
                          ),
                      );
            }),
            pointer: Effect.fnUntraced(function* (e: Frozen<UiPointerInput>, next: Next<'ui.pointer'>) {
                const heard = Option.flatMap(render, (held) => Option.fromUndefinedOr(held.Backdrop?.[e.scene]?.pointer));
                yield* Option.all([heard, yield* Ref.get(latest)]).pipe(
                    Option.map(([handle, current]) => Effect.catchCause(handle(e, current), (cause) => Effect.logWarning('backdrop pointer handler failed', cause).pipe(Effect.annotateLogs({ scene: e.scene }))).pipe(Effect.andThen(invalidateRender))),
                    Effect.transposeOption,
                );
                return yield* HostCall.engine('ui.pointer', e.scene, () => next(e));
            }),
            closePane: Effect.fnUntraced(function* (e: Frozen<PaneCloseInput>, next: Next<'ui.close'>) {
                const closes = Option.flatMap(render, (held) => Option.fromNullishOr(held.Pane?.[e.id]?.closes));
                const passes = yield* Option.match(closes, {
                    onNone: () => Effect.succeed(true),
                    onSome: (check) => Effect.flatMap(listPanes, (panes) => (Array.some(panes, ({ id }) => id === e.id) ? Effect.catchCause(check, (cause) => Effect.as(Effect.logWarning('pane close handler failed', cause).pipe(Effect.annotateLogs({ pane: e.id })), true)) : Effect.succeed(true))),
                });
                return passes ? yield* HostCall.engine('ui.close', e.id, () => next(e)) : { value: undefined };
            }),
            compact: SubscriptionRef.update(
                placedRows,
                Record.filter((row) => row.fullscreen || Struct.keys(row.onScreen).some((surface) => surface !== 'terminal')),
            ),
        };
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeUi };
