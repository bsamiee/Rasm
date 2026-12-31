import type { AskOptions, PaneOpenArgs, PromptBox, PromptDecoration, PromptPainted, RasterProps, ThemeSetArgs, UiScrollArgs } from 'claude-code';
import { Array, Context, Effect, Equivalence, Formatter, Function, Layer, Option, Predicate, PubSub, Record, Ref, Result, Schema, Semaphore, Stream, String, SubscriptionRef } from 'effect';
import { ModError } from '#/errors';
import { SessionState } from '#/host/session-state';
import { Answer } from '#/session/answer';
import { Engine } from '#/session/engine';

// --- [VALUES] --------------------------------------------------------------------------

const ANSWERED_PARTS = /(?<=^|, )(?:"(?:[^"\\]|\\.)*"(?=, |$)|(?:(?!, )[\s\S])*)/gv;
const UNSET = 0x01_00_00_00;

// --- [TYPES] ---------------------------------------------------------------------------

type Choice<L extends string> = { readonly label: L; readonly description?: string; readonly preview?: string };
type Question<L extends string> = Required<Pick<AskOptions, 'header'>> & Pick<AskOptions, 'multiSelect'> & { readonly question: string; readonly options: readonly [Choice<L>, Choice<L>, Choice<L>?, Choice<L>?] };

const Answered = Schema.Struct({ answers: Schema.Record(Schema.String, Schema.String), annotations: Schema.optional(Schema.Record(Schema.String, Schema.Struct({ notes: Schema.optional(Schema.String), unanswered: Schema.optional(Schema.String) }))) });

class Ui extends Context.Service<Ui>()('@rasm/claude-mods/session/ui', {
    make: Effect.fnUntraced(function* (panes: Record.ReadonlyRecord<string, Omit<PaneOpenArgs, 'id'>>) {
        const [engine, state, bandLock, themeLock] = yield* Effect.all([Engine, SessionState, Semaphore.make(1), Semaphore.make(1)]);
        const plugin = engine.plugin.name;
        const redraw = engine.ui.invalidate('ui.render');
        const notify = (key: string, label: string) => Effect.flatMap(engine.ui.notify(label, { key }), (result) => (result.isSent ? Effect.void : Effect.log('notification skipped').pipe(Effect.annotateLogs({ key, reason: result.reason }))));

        const writeBand = Effect.fnUntraced(
            function* (group: string, rows: Record.ReadonlyRecord<string, { readonly label: string; readonly onPress: Effect.Effect<unknown, object> }>) {
                const before = yield* Ref.modify(state.bands, (groups) => [groups[group] ?? {}, Record.isEmptyReadonlyRecord(rows) ? Record.remove(groups, group) : Record.set(groups, group, rows)]);
                const addedRows = Record.toEntries(rows).filter(([key]) => !Record.has(before, key));
                const removedKeys = Record.keys(before).filter((key) => !Record.has(rows, key));
                yield* sameLabels(before, rows) ? Effect.void : redraw;
                yield* Effect.validate([...addedRows.map(([key, { label }]) => notify(key, label)), ...removedKeys.map(engine.ui.cancelNotify)], Function.identity, { discard: true }).pipe(Effect.mapError(Array.headNonEmpty));
            },
            (write) => Semaphore.withPermit(bandLock, Effect.uninterruptible(write)),
        );

        yield* Effect.addFinalizer(() => Effect.flatMap(Ref.get(state.bands), (groups) => Effect.forEach(Record.keys(groups), (group) => Effect.ignore(writeBand(group, {}), { log: 'Warn', message: 'band not cleared' }), { discard: true })));

        const raster = (box: PromptBox, decorate: (box: PromptBox) => PromptDecoration[], repaints: number): Effect.Effect<PromptPainted, ModError> =>
            Effect.filterOrElse(
                engine.prompt.paint({ text: box.text, decorations: decorate(box) }),
                (painted) => painted.isPainted || painted.text === box.text || repaints === 0,
                (painted) => raster(painted, decorate, repaints - 1),
            );

        const openAndScroll = Effect.fnUntraced(function* (pane: PaneOpenArgs, reveal: Omit<UiScrollArgs, 'in'>) {
            const [openPanes, draws] = yield* Effect.all([engine.ui.panes(), PubSub.subscribe(state.drawnPanes)]);
            const placement = yield* engine.ui.open(pane);
            const awaitDraw = Effect.repeat(PubSub.take(draws), { until: (requestId) => requestId === pane.id });
            const whenDrawn = openPanes.some(({ id, isPlaced }) => id === pane.id && isPlaced) ? Effect.void : awaitDraw.pipe(Effect.andThen(redraw), Effect.andThen(awaitDraw));
            yield* placement.isPlaced && placement.origin === undefined ? Effect.andThen(whenDrawn, engine.ui.scroll({ ...reveal, in: pane.id })) : Effect.void;
            return placement;
        }, Effect.scoped);

        return {
            ask: Effect.fnUntraced(
                function* <const L extends string>(question: Question<L>) {
                    const { multiSelect = false, options, question: questionText } = question;
                    const input = { questions: [{ ...question, multiSelect, options: Array.filter(options, Predicate.isNotUndefined).map((choice) => ({ description: '', ...choice })) }] };
                    const { isError, result, text } = yield* engine.agent.call({ tool: 'AskUserQuestion', input });
                    yield* isError === true ? ModError.of({ _tag: 'InvalidReply', detail: text ?? Formatter.format(result) }, 'AskUserQuestion', result) : Effect.void;
                    const { answers, annotations } = yield* Effect.mapError(decodeAnswered(result), ModError.from({ _tag: 'InvalidReply', detail: 'no answer' }, questionText));
                    const { notes, unanswered } = annotations?.[questionText] ?? {};
                    const reply = yield* Effect.fromNullishOr(unanswered === undefined ? (answers[questionText] ?? (notes === undefined ? undefined : '')) : '').pipe(Effect.mapError(() => ModError.of({ _tag: 'InvalidReply', detail: 'no answer' }, questionText, result)));
                    return readAnswer(question, reply, unanswered === undefined ? Option.filter(Option.fromUndefinedOr(notes), String.isNonEmpty) : Option.none());
                },
                Effect.catchReason('ModError', 'Denied', (_, denied) => Effect.flatMap(engine.session.surfaces(), (surfaces) => (Array.isReadonlyArrayEmpty(surfaces) ? Effect.fail(denied) : Effect.succeed(Answer.Declined())))),
            ),
            band: <R>(group: string, rows: Record.ReadonlyRecord<string, { readonly label: string; readonly onPress: Effect.Effect<unknown, object, R> }>) =>
                Effect.flatMap(Effect.context<R>(), (context) =>
                    writeBand(
                        group,
                        Record.map(rows, ({ label, onPress }) => ({ label, onPress: Effect.provideContext(onPress, context) })),
                    ),
                ),
            openPane: Effect.fnUntraced(function* ({ id, ...override }: PaneOpenArgs, reveal?: Omit<UiScrollArgs, 'in'>) {
                const declared = yield* Effect.fromOption(Record.get(panes, id), () => ModError.of({ _tag: 'Unconfigured' }, `pane ${id}`));
                const pane = { ...declared, ...override, id };
                return yield* reveal === undefined ? engine.ui.open(pane) : openAndScroll(pane, reveal);
            }),
            place: (id: string) => Effect.tap(engine.ui.place({ id }), ({ requestId }) => (requestId === undefined ? Effect.void : state.place(id, requestId))),
            placedRows: Stream.changes(SubscriptionRef.changes(state.placedRows)),
            theme: {
                set: (attributes: ThemeSetArgs) => Effect.tap(engine.theme.set(attributes), Ref.set(state.theme, { standing: Option.some({ plugin, attributes }), previews: [] })).pipe(Semaphore.withPermit(themeLock)),
                clear: () => Effect.tap(engine.theme.clear(), Ref.set(state.theme, { standing: Option.none(), previews: [] })).pipe(Semaphore.withPermit(themeLock)),
                preview: (attributes: ThemeSetArgs) => {
                    const preview = { plugin, attributes };
                    return Effect.acquireRelease(
                        Effect.gen(function* () {
                            const { standing } = yield* Ref.get(state.theme);
                            const otherTheme = Option.filter(standing, (theme) => theme.plugin !== plugin && theme.attributes.backdrop?.scene !== undefined);
                            yield* Option.match(otherTheme, { onNone: () => Effect.void, onSome: (theme) => ModError.of({ _tag: 'Conflict', owner: theme.plugin }, `backdrop scene ${theme.attributes.backdrop?.scene ?? ''}`) });
                            const result = yield* engine.theme.set(attributes);
                            yield* Ref.update(state.theme, (current) => ({ ...current, previews: Array.append(current.previews, preview) }));
                            return result;
                        }).pipe(Semaphore.withPermit(themeLock)),
                        () =>
                            Effect.gen(function* () {
                                const { standing, previews } = yield* Ref.get(state.theme);
                                const remaining = previews.filter((theme) => theme !== preview);
                                yield* Ref.set(state.theme, { standing, previews: remaining });
                                const nextTheme = Option.orElse(Array.last(remaining), () => standing);
                                yield* previews.at(-1) === preview ? Option.match(nextTheme, { onNone: engine.theme.clear, onSome: (theme) => engine.theme.set(theme.attributes) }) : Effect.void;
                            }).pipe(Semaphore.withPermit(themeLock), Effect.ignore({ log: 'Warn', message: 'theme preview not restored' })),
                    );
                },
            },
            paintDraft: (decorate: (box: PromptBox) => PromptDecoration[], { repaints = 8 }: { readonly repaints?: number } = {}) => Effect.flatMap(engine.prompt.read(), (box) => raster(box, decorate, repaints)),
        };
    }),
}) {
    static readonly layer = (panes: Parameters<typeof Ui.make>[0] = {}) => Layer.effect(this, this.make(panes));

    static readonly raster = (props: Omit<RasterProps, 'cells'>, cell: (column: number, row: number) => { readonly glyph: string; readonly foreground?: number | undefined; readonly background?: number | undefined }): RasterProps => {
        const columns = Math.max(0, Math.trunc(props.columns));
        const rows = Math.max(0, Math.trunc(props.rows));
        const words = Uint32Array.from(
            globalThis.Array.from({ length: columns * rows }, (_, index) => {
                const { glyph, foreground = UNSET, background = UNSET } = cell(index % columns, Math.trunc(index / columns));
                return [glyph.codePointAt(0) ?? 0x20, foreground, background];
            }).flat(),
        );
        return { ...props, columns, rows, cells: new Uint8Array(words.buffer).toBase64() };
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeAnswered = Schema.decodeUnknownEffect(Answered);
const decodeQuoted = Schema.decodeOption(Schema.fromJsonString(Schema.String));
const sameLabels = Record.makeEquivalence(Equivalence.mapInput(Equivalence.String, (row: { readonly label: string }) => row.label));

const readAnswer = <L extends string>({ options, multiSelect }: Question<L>, text: string, notes: Option.Option<string>): Answer<L> => {
    const labels = new Map<string, L>(Array.filter(options, Predicate.isNotUndefined).map(({ label }) => [label, label]));
    const parts = multiSelect === true ? Array.fromIterable(text.matchAll(ANSWERED_PARTS)).map(([part]) => ({ part, word: Option.getOrElse(decodeQuoted(part), () => part) })) : [{ part: text, word: text }];
    const [labeledParts, typedParts] = Array.partition(
        parts.filter(({ part }) => part !== ''),
        ({ part, word }) => Result.fromNullishOr(labels.get(part) ?? labels.get(word), () => word),
    );
    const other = Option.map(Option.liftPredicate(typedParts, Array.isReadonlyArrayNonEmpty), Array.join(', '));
    return Array.match(labeledParts, {
        onNonEmpty: (picked) => Answer.Picked({ labels: picked, other, notes }),
        onEmpty: () => Option.match(other, { onSome: (words) => Answer.Other({ text: words, notes }), onNone: () => Option.match(notes, { onSome: (noted) => Answer.Noted({ notes: noted }), onNone: () => Answer.Declined() }) }),
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ui };
