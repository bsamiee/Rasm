import { describe, expect, it } from '@effect/vitest';
import { makeUi } from '@rasm/claude-harness/host/ui';
import type { EngineInterface, Next, RenderElement, RenderInput } from 'claude-code';
import { Array, Chunk, Effect, Exit, MutableRef, Number, Option, Ref, Scope, Stream } from 'effect';
import { FakeEngine } from '#/fake-engine';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PALETTE = { question: 'Palette?', header: 'Palette', options: [{ label: 'Blue, green' }, { label: 'Red' }] } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const uiFor = (nouns: Parameters<typeof FakeEngine.make>[0], observedTheme = MutableRef.make<makeUi['ThemeObservation']>([0, Option.none()])) => Effect.map(makeUi(FakeEngine.make(nouns), { observedTheme, run: Effect.runPromise }), ({ service }) => service);
const themed = Effect.fnUntraced(function* () {
    const scenes = MutableRef.make<readonly (string | undefined)[]>([]);
    const observed = MutableRef.make<makeUi['ThemeObservation']>([0, Option.none()]);
    const ui = yield* uiFor(
        {
            theme: {
                set: ({ backdrop }) => {
                    MutableRef.update(scenes, Array.append(backdrop?.scene));
                    return Promise.resolve({ isDrawn: true, requestId: 'theme' });
                },
            },
        },
        observed,
    );
    return { ui, scenes, observed };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Ui', () => {
    it.effect.each([
        { text: '"Blue, green", Red, "custom, shade"', notes: 'saturated', wanted: { _tag: 'Picked', labels: ['Blue, green', 'Red'], other: Option.some('custom, shade'), notes: Option.some('saturated') } },
        { text: '"custom, shade"', notes: '', wanted: { _tag: 'Other', text: 'custom, shade', notes: Option.none() } },
        { text: '', notes: 'not sure', wanted: { _tag: 'Noted', notes: 'not sure' } },
        { text: '', notes: '', wanted: { _tag: 'Declined' } },
    ])('distinguishes quoted choices, typed answers, notes and decline: $text / $notes', ({ text, notes, wanted }) =>
        Effect.gen(function* () {
            const question = { question: 'Which color?', header: 'Color', multiSelect: true, options: [{ label: 'Blue, green' }, { label: 'Red' }] } as const;
            const ui = yield* uiFor({ agent: { call: () => Promise.resolve({ result: { answers: { 'Which color?': text }, annotations: { 'Which color?': { notes } } } }) } });

            expect(yield* ui.ask(question)).toStrictEqual(wanted);
        }),
    );

    it.effect.each<{ readonly reply: string; readonly called: Awaited<ReturnType<EngineInterface['agent']['call']>>; readonly wanted: object }>([
        { reply: 'a label that holds a comma', called: { result: { answers: { 'Palette?': 'Blue, green' } } }, wanted: { _tag: 'Picked', labels: ['Blue, green'], other: Option.none(), notes: Option.none() } },
        { reply: 'a denial', called: { deny: 'dismissed' }, wanted: { _tag: 'Declined' } },
        { reply: 'a question left unanswered', called: { result: { answers: {}, annotations: { 'Palette?': { unanswered: 'skipped' } } } }, wanted: { _tag: 'Declined' } },
    ])('reads $reply to a single-choice question as $wanted._tag', ({ called, wanted }) =>
        Effect.gen(function* () {
            const ui = yield* uiFor({ agent: { call: () => Promise.resolve(called) } });

            expect(yield* ui.ask(PALETTE)).toStrictEqual(wanted);
        }),
    );

    it.effect.each<{ readonly reply: string; readonly called: Awaited<ReturnType<EngineInterface['agent']['call']>>; readonly reason: object }>([
        { reply: 'an error', called: { isError: true, text: 'broken', result: {} }, reason: { _tag: 'Refused', event: 'agent.call', detail: 'broken' } },
        { reply: 'no answer to it', called: { result: { answers: {} } }, reason: { _tag: 'InvalidReply', detail: 'no answer' } },
    ])('fails a question whose reply holds $reply', ({ called, reason }) =>
        Effect.gen(function* () {
            const ui = yield* uiFor({ agent: { call: () => Promise.resolve(called) } });

            expect((yield* Effect.flip(ui.ask(PALETTE))).reason).toStrictEqual(reason);
        }),
    );

    it.effect('restores the theme under each preview as it closes, down to the one set before them', () =>
        Effect.gen(function* () {
            const { ui, scenes } = yield* themed();
            yield* ui.theme.set({ backdrop: { scene: 'base' } });
            yield* ui.theme.preview({ backdrop: { scene: 'outer' } }).pipe(Effect.andThen(Effect.scoped(ui.theme.preview({ backdrop: { scene: 'inner' } }))), Effect.scoped);

            expect(MutableRef.get(scenes)).toStrictEqual(['base', 'outer', 'inner', 'outer', 'base']);
        }),
    );

    it.effect('leaves the top preview shown as one under it closes, then skips that one', () =>
        Effect.gen(function* () {
            const { ui, scenes } = yield* themed();
            const [outer, inner] = yield* Effect.all([Scope.make(), Scope.make()]);
            yield* ui.theme.set({ backdrop: { scene: 'base' } });
            yield* ui.theme.preview({ backdrop: { scene: 'outer' } }).pipe(Scope.provide(outer));
            yield* ui.theme.preview({ backdrop: { scene: 'inner' } }).pipe(Scope.provide(inner));
            yield* Scope.close(outer, Exit.void);

            expect(MutableRef.get(scenes)).toStrictEqual(['base', 'outer', 'inner']);

            yield* Scope.close(inner, Exit.void);

            expect(MutableRef.get(scenes)).toStrictEqual(['base', 'outer', 'inner', 'base']);
        }),
    );

    it.effect('leaves a theme another plugin set over a preview as the preview closes', () =>
        Effect.gen(function* () {
            const { ui, scenes, observed } = yield* themed();
            yield* Effect.scoped(
                ui.theme.preview({ backdrop: { scene: 'ours' } }).pipe(
                    Effect.andThen(
                        Effect.sync(() => {
                            MutableRef.set(observed, [1, Option.some({ plugin: 'other', attributes: { backdrop: { scene: 'theirs' } } })]);
                        }),
                    ),
                ),
            );

            expect(MutableRef.get(scenes)).toStrictEqual(['ours']);
        }),
    );

    it.effect('does not replace a backdrop owned by another plugin', () =>
        Effect.gen(function* () {
            const observed = MutableRef.make<makeUi['ThemeObservation']>([3, Option.some({ plugin: 'other', attributes: { backdrop: { scene: 'their-scene' } } })]);
            const ui = yield* uiFor({}, observed);
            const failure = yield* ui.theme.preview({ backdrop: { scene: 'ours' } }).pipe(Effect.flip, Effect.scoped);

            expect(failure.reason).toStrictEqual({ _tag: 'Conflict', owner: 'other' });
        }),
    );

    it.effect('repaints a draft edited while it was painted, over its new text', () =>
        Effect.gen(function* () {
            const paints = MutableRef.make(Chunk.empty<unknown>());
            const ui = yield* uiFor({
                prompt: {
                    read: () => Promise.resolve({ text: 'red', cursor: 3 }),
                    paint: (request) => {
                        MutableRef.update(paints, Chunk.append(request));
                        return Promise.resolve({ text: 'orange', cursor: 6, isPainted: request.text === 'orange' });
                    },
                },
            });

            expect(yield* ui.draft.paint((box) => [{ start: 0, end: box.text.length, bold: true }])).toStrictEqual({ text: 'orange', cursor: 6, isPainted: true });
            expect(Chunk.toReadonlyArray(paints.current)).toStrictEqual([
                { text: 'red', decorations: [{ start: 0, end: 3, bold: true }] },
                { text: 'orange', decorations: [{ start: 0, end: 6, bold: true }] },
            ]);
        }),
    );

    it.effect('paints an unedited draft once where the host does not paint it', () =>
        Effect.gen(function* () {
            const paints = MutableRef.make(0);
            const ui = yield* uiFor({
                prompt: {
                    read: () => Promise.resolve({ text: 'steady', cursor: 6 }),
                    paint: () => {
                        MutableRef.update(paints, Number.increment);
                        return Promise.resolve({ text: 'steady', cursor: 6, isPainted: false });
                    },
                },
            });

            expect(yield* ui.draft.paint(() => [])).toStrictEqual({ text: 'steady', cursor: 6, isPainted: false });
            expect(MutableRef.get(paints)).toBe(1);
        }),
    );

    it.effect('bounds draft repaint attempts when every response races a new text revision', () =>
        Effect.gen(function* () {
            const cap = 50;
            const requested = MutableRef.make(Chunk.empty<string>());
            const ui = yield* uiFor({
                prompt: {
                    read: () => Promise.resolve({ text: 'revision-0', cursor: 0 }),
                    paint: (request) => {
                        const count = Chunk.size(requested.current) + 1;
                        MutableRef.update(requested, Chunk.append(request.text ?? ''));
                        return Promise.resolve({ text: `revision-${count}`, cursor: 0, isPainted: count >= cap });
                    },
                },
            });
            const painted = yield* ui.draft.paint(() => []);
            const attempts = Chunk.toReadonlyArray(requested.current);

            expect(attempts.length).toBeGreaterThan(1);
            expect(attempts.length).toBeLessThan(cap);
            expect(attempts).toStrictEqual(attempts.map((_, index) => `revision-${index}`));
            expect(painted).toStrictEqual({ text: `revision-${attempts.length}`, cursor: 0, isPainted: false });
        }),
    );

    it.effect('leaves the place above the prompt to the host while it shows a survey', () =>
        Effect.gen(function* () {
            const rows = yield* Ref.make<Readonly<Record<string, Readonly<Record<string, string>>>>>({ g: { k: 'Action' } });
            const { drawBand } = yield* makeUi(FakeEngine.make(), { observedTheme: MutableRef.make<makeUi['ThemeObservation']>([0, Option.none()]), run: Effect.runPromise, band: { press: () => Effect.void, rows } });
            const signal = yield* Effect.abortSignal;
            const survey: RenderElement = { type: 'Box', props: {} };
            const input: RenderInput<'AbovePrompt'> = { surface: 'terminal', component: 'AbovePrompt', requestId: 'band-1', props: { hasSurvey: true, isCollapsed: false, isWorking: false, maxRows: 10, bodyColumns: 80, scroll: { offset: 0, bodyRows: 10 }, view: {} } };

            expect(
                yield* drawBand(
                    input,
                    Object.assign(() => Promise.resolve(survey), { signal }),
                ),
            ).toBe(survey);
        }),
    );

    it.effect.each([
        { allowed: false, asked: 0, answer: { value: undefined } },
        { allowed: true, asked: 1, answer: { deny: 'upstream' } },
    ])('asks the host to close a pane only where the pane allows it: $allowed', ({ allowed, asked, answer }) =>
        Effect.gen(function* () {
            const calls = MutableRef.make(0);
            const host = FakeEngine.make({ ui: { panes: () => Promise.resolve([{ id: 'inspector', title: 'Inspector', isShown: true, isFocused: false, isPlaced: true }]) } });
            const { closePane } = yield* makeUi(host, { observedTheme: MutableRef.make<makeUi['ThemeObservation']>([0, Option.none()]), run: Effect.runPromise, render: { state: Stream.succeed(0), Pane: { inspector: { title: 'Inspector', draw: (_e, _s, next) => next(), closes: Effect.succeed(allowed) } } } });
            const signal = yield* Effect.abortSignal;
            const close = () => {
                MutableRef.update(calls, Number.increment);
                return Promise.resolve({ deny: 'upstream' as const });
            };
            const next = Object.assign(close, { event: 'ui.close' as const, to: close, is: (_pattern: unknown, _e: unknown): _e is never => false, signal, origin: { plugin: 'engine', tier: 'core' as const }, budget: { ms: 0, remainingMs: Infinity }, trace: [] }) satisfies Next<'ui.close'>;

            expect(yield* closePane({ id: 'inspector', origin: { kind: 'person' } }, next)).toStrictEqual(answer);
            expect(MutableRef.get(calls)).toBe(asked);
        }),
    );
});
