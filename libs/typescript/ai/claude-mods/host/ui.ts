import type {
    AskOptions,
    ElementName,
    EngineInterface,
    Frozen,
    InvalidatableEventName,
    NotifyOptions,
    OnScreen,
    PaneCloseArgs,
    PaneCloseInput,
    PaneOpenArgs,
    PromptBox,
    PromptComposeArgs,
    PromptDecoration,
    PromptFillArgs,
    PromptMediaArgs,
    PromptPainted,
    PromptSuggestArgs,
    RenderComponent,
    RenderElement,
    RenderInput,
    RenderSurface,
    SiteView,
    ThemeSetArgs,
    ToastOptions,
    UiBlitArgs,
    UiCopyArgs,
    UiFocusArgs,
    UiPointerInput,
    UiScrollArgs,
} from 'claude-code';
import { Array, Cause, Context, Effect, Equivalence, FiberSet, Formatter, Match, MutableRef, Option, Predicate, PubSub, Record, Ref, Result, Schema, Semaphore, Stream, String, Struct, SubscriptionRef } from 'effect';
import { ModError } from '#/errors';
import { call } from '#/host/call';
import type { Failure } from '#/mod';
import { Answer } from '#/session/answer';
import { ModElement } from '#/session/element';
import type { Render, Row } from '#/session/render';

// --- [VALUES] --------------------------------------------------------------------------

const ANSWERED_PARTS = /(?<=^|, )(?:"(?:[^"\\]|\\.)*"(?=, |$)|(?:(?!, )[\s\S])*)/gv;
const REPAINTS = 8;

// --- [TYPES] ---------------------------------------------------------------------------

type Choice<L extends string> = { readonly label: L; readonly description?: string; readonly preview?: string };
type Question<L extends string> = Required<Pick<AskOptions, 'header'>> & Pick<AskOptions, 'multiSelect'> & { readonly question: string; readonly options: readonly [Choice<L>, Choice<L>, Choice<L>?, Choice<L>?] };
type ShownTheme = { readonly plugin: string; readonly attributes: Frozen<ThemeSetArgs> };
type PlacedRow = { readonly requestId: string; readonly onScreen: Partial<Record.ReadonlyRecord<RenderSurface, Option.Option<OnScreen>>>; readonly fullscreen: boolean };

const Answered = Schema.Struct({ answers: Schema.Record(Schema.String, Schema.String), annotations: Schema.optional(Schema.Record(Schema.String, Schema.Struct({ notes: Schema.optional(Schema.String), unanswered: Schema.optional(Schema.String) }))) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeQuoted = Schema.decodeOption(Schema.fromJsonString(Schema.String));
const decodeAnswered = Schema.decodeUnknownEffect(Answered);

const readAnswer = <L extends string>({ options, multiSelect }: Question<L>, text: string, notes: Option.Option<string>): Answer<L> => {
    const labels = new Map<string, L>(options.flatMap((choice) => (choice === undefined ? [] : [[choice.label, choice.label] as const])));
    const parts = multiSelect === true ? text.matchAll(ANSWERED_PARTS).map(([part]) => part) : [text];
    const [picked, typed] = Array.partition(Array.filter(Array.fromIterable(parts), String.isNonEmpty), (part) =>
        Option.firstSomeOf([Option.some(part), multiSelect === true ? decodeQuoted(part) : Option.none<string>()].map(Option.flatMapNullishOr((label) => labels.get(label)))).pipe(Result.fromOption(() => Option.getOrElse(multiSelect === true ? decodeQuoted(part) : Option.none<string>(), () => part))),
    );
    const other = Option.map(Option.liftPredicate(typed, Array.isReadonlyArrayNonEmpty), Array.join(', '));
    return Array.match(picked, {
        onNonEmpty: (matched) => Answer.Picked({ labels: matched, other, notes }),
        onEmpty: () => Option.match(other, { onSome: (typedText) => Answer.Other({ text: typedText, notes }), onNone: () => Option.match(notes, { onSome: (noted) => Answer.Noted({ notes: noted }), onNone: () => Answer.Declined() }) }),
    });
};

const sameLabels = Record.makeEquivalence(Equivalence.mapInput(Equivalence.String, (row: { readonly label: string }) => row.label));
const isElement = <T>(value: T): value is Extract<T, ModElement<unknown>> => Predicate.hasProperty(value, '_tag') && Predicate.isString(value._tag) && !Predicate.hasProperty(value, 'type');

const lowerElement = <R>(table: Partial<Record.ReadonlyRecord<ElementName, { make(props: object): RenderElement }['make']>>, run: (effect: Effect.Effect<unknown, Failure, R>, e: unknown) => Promise<unknown>, node: ModElement<R>): RenderElement => {
    const { _tag, children } = node;
    const lowered = Array.ensure(children ?? []).map((child) => (isElement(child) ? lowerElement(table, run, child) : child));
    const build = table[_tag];
    return build === undefined
        ? Fragment({ children: lowered.map((child) => (Predicate.isNumber(child) ? `${child}` : child)).filter((child) => Predicate.isString(child) || Predicate.isObject(child)) })
        : build({
              ...Record.map<string, { handle(...args: readonly unknown[]): Effect.Effect<unknown, Failure, R> }['handle'] | string | number | boolean | readonly unknown[] | Readonly<Record<string, unknown>> | undefined, unknown>({ ...Struct.omit(node, ['_tag', 'children']) }, (value) =>
                  Predicate.isFunction(value) ? (...args: readonly unknown[]) => run(value(...args), args.at(-1)) : value,
              ),
              ...(children !== undefined && { children: lowered }),
          });
};

function makeUi<S, R>($: EngineInterface, { render, theme }: { readonly render: Render<S, R> | undefined; readonly theme: MutableRef.MutableRef<{ readonly over: Option.Option<ShownTheme>; readonly previews: readonly ShownTheme[] }> }) {
    const plugin = $.plugin.name;
    return Effect.gen(function* () {
        const [latest, drawn, placedRows, bandRows, bandLock, themeLock] = yield* Effect.all([
            Ref.make(Option.none<S>()),
            PubSub.unbounded<string>(),
            SubscriptionRef.make<Record.ReadonlyRecord<string, PlacedRow>>({}),
            Ref.make<Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, { readonly label: string; readonly onPress: Effect.Effect<unknown, Failure> }>>>({}),
            Semaphore.make(1),
            Semaphore.make(1),
        ]);
        const redraw = Effect.sync(() => {
            $.ui.invalidate('ui.render');
        });
        const panes = call('ui.panes', plugin, () => $.ui.panes());
        const scroll = (args: UiScrollArgs) => Effect.asVoid(call('ui.scroll', args.in ?? Formatter.format(args.to), () => $.ui.scroll(args)));
        const notify = (key: string, text: Option.Option<string>, options?: Omit<NotifyOptions, 'key'>) =>
            Option.match(text, {
                onNone: () => Effect.asVoid(call('ui.cancelNotify', key, () => $.ui.cancelNotify(key))),
                onSome: (body) =>
                    Effect.flatMap(
                        call('ui.notify', key, () => $.ui.notify(body, { ...options, key })),
                        (sent) => (sent.isSent ? Effect.void : Effect.log('notification skipped').pipe(Effect.annotateLogs({ key, reason: sent.reason }))),
                    ),
            });
        const writeBand = Effect.fnUntraced(
            function* (group: string, held: Record.ReadonlyRecord<string, { readonly label: string; readonly onPress: Effect.Effect<unknown, Failure> }>) {
                const previous = yield* Ref.modify(bandRows, (groups) => [groups[group] ?? {}, Record.isEmptyReadonlyRecord(held) ? Record.remove(groups, group) : Record.set(groups, group, held)]);
                yield* sameLabels(previous, held) ? Effect.void : redraw;
                yield* Effect.validate(Record.keys(Record.difference(held, previous)), (key) => notify(key, Option.map(Record.get(held, key), Struct.get('label'))), { discard: true }).pipe(Effect.mapError(Array.headNonEmpty));
            },
            (write) => Semaphore.withPermit(bandLock, Effect.uninterruptible(write)),
        );
        const setBand = <Needs>(group: string, rows: Record.ReadonlyRecord<string, { readonly label: string; readonly onPress: Effect.Effect<unknown, Failure, Needs> }>) =>
            Effect.flatMap(Effect.context<Needs>(), (context) =>
                writeBand(
                    group,
                    Record.map(rows, ({ label, onPress }) => ({ label, onPress: Effect.provideContext(onPress, context) })),
                ),
            );
        yield* Effect.addFinalizer(() => Effect.flatMap(Ref.get(bandRows), (groups) => Effect.forEach(Record.keys(groups), (group) => Effect.ignore(writeBand(group, {}), { log: 'Warn', message: 'band not cleared' }), { discard: true })));
        const paint = (box: PromptBox, runs: (box: PromptBox) => PromptDecoration[], repaints = REPAINTS): Effect.Effect<PromptPainted, ModError> =>
            Effect.filterOrElse(
                call('prompt.paint', 'main', () => $.prompt.paint({ text: box.text, decorations: runs(box) })),
                (painted) => painted.isPainted || painted.text === box.text || repaints === 0,
                (painted) => paint(painted, runs, repaints - 1),
            );
        const setPlaced = (id: string, requestId: string, change: Partial<PlacedRow> = {}) =>
            SubscriptionRef.update(placedRows, (held) =>
                Record.set(held, id, {
                    ...Option.getOrElse(
                        Option.filter(Record.get(held, id), (row) => row.requestId === requestId),
                        (): PlacedRow => ({ requestId, onScreen: {}, fullscreen: false }),
                    ),
                    ...change,
                }),
            );
        const setTheme = (attributes: Frozen<ThemeSetArgs>) => call('theme.set', plugin, () => $.theme.set(attributes));
        const clearTheme = call('theme.clear', plugin, () => $.theme.clear());
        const standing = (over: Option.Option<ShownTheme>) =>
            Effect.sync(() => {
                MutableRef.set(theme, { over, previews: [] });
            });
        const service = {
            draft: {
                read: call('prompt.read', 'main', () => $.prompt.read()),
                fill: (args: PromptFillArgs) => call('prompt.fill', 'main', () => $.prompt.fill(args)),
                paint: (runs: (box: PromptBox) => PromptDecoration[]) =>
                    Effect.flatMap(
                        call('prompt.read', 'main', () => $.prompt.read()),
                        (box) => paint(box, runs),
                    ),
                compose: (args?: PromptComposeArgs) => call('prompt.compose', 'main', () => $.prompt.compose(args)),
                media: (args: PromptMediaArgs) => call('prompt.read', args.id, () => $.prompt.media(args)),
                suggest: (args: PromptSuggestArgs) => call('prompt.suggest', 'main', () => $.prompt.suggest(args)),
            },
            panes: {
                list: panes,
                close: (pane: PaneCloseArgs) => call('ui.close', pane.id, () => $.ui.close(pane)),
                open: Effect.fnUntraced(function* ({ id, ...override }: PaneOpenArgs, reveal?: Omit<UiScrollArgs, 'in'>) {
                    const row = yield* Effect.fromOption(Option.fromUndefinedOr(render?.Pane?.[id]), () => ModError.of({ _tag: 'Unconfigured' }, `pane ${id}`));
                    const [isStanding, draws] = yield* Effect.all([
                        Effect.map(
                            panes,
                            Array.some((pane) => pane.id === id && pane.isPlaced),
                        ),
                        PubSub.subscribe(drawn),
                    ]);
                    const opened = yield* call('ui.open', id, () => $.ui.open({ ...Struct.omit(row, ['draw', 'closes']), ...override, id }));
                    const settled = Effect.repeat(PubSub.take(draws), { until: (requestId) => requestId === id });
                    yield* reveal === undefined || !opened.isPlaced || opened.origin !== undefined ? Effect.void : Effect.andThen(isStanding ? Effect.void : settled.pipe(Effect.andThen(redraw), Effect.andThen(settled)), scroll({ ...reveal, in: id }));
                    return opened;
                }, Effect.scoped),
            },
            placed: {
                place: (id: string) =>
                    Effect.tap(
                        call('ui.place', id, () => $.ui.place({ id })),
                        ({ requestId }) => (requestId === undefined ? Effect.void : setPlaced(id, requestId)),
                    ),
                blit: (args: UiBlitArgs) => Effect.asVoid(call('ui.blit', args.key, () => $.ui.blit(args))),
                rows: Stream.changes(SubscriptionRef.changes(placedRows)),
            },
            theme: {
                set: (attributes: ThemeSetArgs) => Effect.tap(setTheme(attributes), standing(Option.some({ plugin, attributes }))).pipe(Semaphore.withPermit(themeLock)),
                clear: Effect.tap(clearTheme, standing(Option.none())).pipe(Semaphore.withPermit(themeLock)),
                preview: (attributes: ThemeSetArgs) => {
                    const entry: ShownTheme = { plugin, attributes };
                    return Effect.acquireRelease(
                        Effect.gen(function* () {
                            const { over } = MutableRef.get(theme);
                            const foreign = Option.filter(over, (held) => held.plugin !== plugin && held.attributes.backdrop?.scene !== undefined);
                            yield* Option.match(foreign, { onNone: () => Effect.void, onSome: (held) => ModError.of({ _tag: 'Conflict', owner: held.plugin }, `backdrop scene ${held.attributes.backdrop?.scene ?? ''}`) });
                            const result = yield* setTheme(attributes);
                            MutableRef.update(theme, (held) => ({ ...held, previews: Array.append(held.previews, entry) }));
                            return result;
                        }).pipe(Semaphore.withPermit(themeLock)),
                        () =>
                            Effect.suspend(() => {
                                const { over, previews } = MutableRef.get(theme);
                                const remaining = previews.filter((held) => held !== entry);
                                MutableRef.set(theme, { over, previews: remaining });
                                const beneath = Option.orElse(Array.last(remaining), () => over);
                                return Option.contains(Array.last(previews), entry) ? Option.match(beneath, { onNone: () => clearTheme, onSome: (held) => setTheme(held.attributes) }) : Effect.void;
                            }).pipe(Semaphore.withPermit(themeLock), Effect.ignore({ log: 'Warn', message: 'theme preview not restored' })),
                    );
                },
            },
            band: setBand,
            toast: (text: Option.Option<string>, options?: ToastOptions) =>
                Effect.sync(() => {
                    $.ui.toast(Option.getOrUndefined(text), options);
                }),
            notify,
            ask: Effect.fnUntraced(
                function* <const L extends string>(question: Question<L>) {
                    const input = { questions: [{ ...question, multiSelect: question.multiSelect ?? false, options: question.options.flatMap((choice) => (choice === undefined ? [] : [{ description: '', ...choice }])) }] };
                    const { isError, result, text } = yield* call('agent.call', 'AskUserQuestion', (signal) => $.agent.call({ tool: 'AskUserQuestion', input }, { signal }));
                    yield* isError === true ? ModError.of({ _tag: 'InvalidReply', detail: text ?? Formatter.format(result) }, 'AskUserQuestion', result) : Effect.void;
                    const { answers, annotations } = yield* Effect.mapError(decodeAnswered(result), ModError.from({ _tag: 'InvalidReply', detail: 'no answer' }, question.question));
                    const { notes, unanswered } = annotations?.[question.question] ?? {};
                    const answered = Option.firstSomeOf([Option.map(Option.fromUndefinedOr(unanswered), () => ''), Option.fromUndefinedOr(answers[question.question]), Option.map(Option.fromUndefinedOr(notes), () => '')]);
                    const replied = yield* Effect.fromOption(answered, () => ModError.of({ _tag: 'InvalidReply', detail: 'no answer' }, question.question, result));
                    return readAnswer(question, replied, unanswered === undefined ? Option.filter(Option.fromUndefinedOr(notes), String.isNonEmpty) : Option.none());
                },
                Effect.catchReason('ModError', 'Refused', () => Effect.succeed(Answer.Declined())),
            ),
            copy: (args: UiCopyArgs) => call('ui.copy', plugin, () => $.ui.copy(args)),
            invalidate: (event: InvalidatableEventName, loop?: { readonly agentId?: string }) =>
                Effect.sync(() => {
                    $.ui.invalidate(event, loop);
                }),
            log: (text: string) =>
                call('session.surfaces', plugin, () => $.session.surfaces()).pipe(
                    Effect.map(Array.isReadonlyArrayNonEmpty),
                    Effect.orElseSucceed(() => false),
                    Effect.flatMap((isShown) =>
                        Effect.sync(() => {
                            $.ui.log(text, { to: isShown ? 'transcript' : 'debug' });
                        }),
                    ),
                ),
            notice: (toolUseId: string, text: Option.Option<string>) =>
                Effect.sync(() => {
                    $.ui.notice(toolUseId, Option.getOrUndefined(text));
                }),
            selection: Effect.map(
                call('ui.selection', plugin, () => $.ui.selection()),
                Option.fromUndefinedOr,
            ),
            status: (text: Option.Option<string>) =>
                Effect.sync(() => {
                    $.ui.status(Option.getOrUndefined(text));
                }),
            view: (view: SiteView) => call('ui.view', plugin, () => $.ui.view(view)),
            focus: (args: UiFocusArgs) => Effect.asVoid(call('ui.focus', args.key, () => $.ui.focus(args))),
            scroll,
        };
        const renderer = Effect.gen(function* () {
            const [context, runPromise] = yield* Effect.all([Effect.context<R>(), FiberSet.makeRuntimePromise<R>()]);
            const provide = <X, E>(effect: Effect.Effect<X, E, R>): Effect.Effect<X, E> => Effect.updateContext(effect, (caller: Context.Context<never>) => Context.merge(caller, context));
            const run = (effect: Effect.Effect<unknown, Failure, R>, e: unknown) => runPromise(Effect.catchCause(effect, (cause) => Effect.logWarning('element handler failed', cause).pipe(Effect.annotateLogs(Predicate.isReadonlyObject(e) ? Struct.pick(e, ['element', 'component', 'requestId', 'surface']) : {}))));
            yield* Stream.changes(render?.state ?? Stream.empty).pipe(
                Stream.runForEach((value) => Effect.andThen(Ref.set(latest, Option.some(value)), redraw)),
                Effect.catchCause((cause) => Effect.logWarning('render state stream failed', cause)),
                Effect.forkScoped,
            );
            const drawBand = (e: Frozen<RenderInput<'AbovePrompt'>>, proceed: Effect.Effect<RenderElement, ModError>) =>
                Effect.flatMap(Ref.get(bandRows), (groups) =>
                    Array.match(e.props.hasSurvey ? [] : Record.toEntries(Record.fromEntries(Record.values(groups).flatMap(Record.toEntries))), {
                        onEmpty: () => proceed,
                        onNonEmpty: (rows) => Effect.succeed(lowerElement<R>($.ui.resolve(e), run, ModElement.Box({ flexDirection: 'column', children: rows.map(([key, { label, onPress }]) => ModElement.Button({ key, label, onPress: () => onPress })) }))),
                    }),
                );
            const drawRow = <C extends RenderComponent>(row: { readonly [K in C]?: Row<K, S, R> }[C], e: Frozen<RenderInput<C>>, proceed: (input: Frozen<RenderInput<C>>) => Effect.Effect<RenderElement, ModError>) =>
                Effect.flatMap(Ref.get(latest), (held) => {
                    const onward: Parameters<Row<C, S, R>>[2] = (rewrite) => proceed(rewrite === undefined ? e : { ...e, props: { ...e.props, ...rewrite } });
                    return Option.match(Option.all({ row: Option.fromUndefinedOr(row), state: held }), {
                        onNone: () => onward(),
                        onSome: (drawing) =>
                            drawing.row(e, drawing.state, onward).pipe(
                                Effect.map((tree) => (isElement(tree) ? lowerElement($.ui.resolve(e), run, tree) : tree)),
                                Effect.catchCause((cause) => Effect.andThen(Effect.logWarning('component render failed', cause).pipe(Effect.annotateLogs({ component: e.component, request: e.requestId })), onward())),
                            ),
                    });
                });
            return {
                draw: (e: Frozen<RenderInput>, proceed: (input: Frozen<RenderInput>) => Effect.Effect<RenderElement, ModError>) =>
                    Match.value(e).pipe(
                        Match.discriminators('component')({
                            AbovePrompt: (above) => drawRow(render?.AbovePrompt, above, (input) => drawBand(input, proceed(input))),
                            Backdrop: (scene) => drawRow(scene.props.plugin === plugin ? render?.Backdrop?.[scene.props.scene]?.draw : undefined, scene, proceed),
                            Pane: (pane) => Effect.ensuring(drawRow(render?.Pane?.[pane.requestId]?.draw, pane, proceed), PubSub.publish(drawn, pane.requestId)),
                            Placed: (placed) => {
                                const { id, onScreen } = placed.props;
                                const recorded = Effect.flatMap(SubscriptionRef.get(placedRows), (held) =>
                                    setPlaced(id, placed.requestId, {
                                        ...(placed.surface === 'terminal' && { fullscreen: placed.viewport?.isFullscreen === true }),
                                        onScreen: { ...Struct.omit(held[id]?.onScreen ?? {}, [placed.surface]), ...(onScreen !== undefined && { [placed.surface]: Option.fromNullOr(onScreen) }) },
                                    }),
                                );
                                return placed.props.plugin === plugin ? Effect.andThen(recorded, drawRow(render?.Placed, placed, proceed)) : proceed(placed);
                            },
                        }),
                        Match.orElse((other) => drawRow(render?.[other.component], other, proceed)),
                        provide,
                    ),
                pointer: (e: Frozen<UiPointerInput>) =>
                    Effect.flatMap(Ref.get(latest), (held) =>
                        Option.match(Option.all({ hear: Option.fromUndefinedOr(render?.Backdrop?.[e.scene]?.pointer), state: held }), { onNone: () => Effect.void, onSome: ({ hear, state }) => Effect.andThen(Effect.ignore(hear(e, state), { log: 'Warn', message: 'backdrop pointer handler failed' }), redraw) }),
                    ).pipe(provide),
                closes: ({ id }: Pick<PaneCloseInput, 'id'>) =>
                    Effect.flatMap(panes, (open) => (Array.some(open, (pane) => pane.id === id) ? (render?.Pane?.[id]?.closes ?? Effect.succeed(true)) : Effect.succeed(true))).pipe(
                        Effect.tapError((error) => Effect.logWarning('pane close handler failed', Cause.fail(error)).pipe(Effect.annotateLogs({ pane: id }))),
                        Effect.orElseSucceed(() => true),
                        provide,
                    ),
                compacted: SubscriptionRef.update(
                    placedRows,
                    Record.filter((row) => row.fullscreen || Struct.keys(row.onScreen).some((surface) => surface !== 'terminal')),
                ),
            };
        });
        return { service, renderer };
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeUi };
