import { describe, expect, it } from '@effect/vitest';
import { makeUi } from '@rasm/claude-harness/host/ui';
import type { ThemeSetArgs } from 'claude-code';
import { Array, Chunk, Effect, MutableRef, Option } from 'effect';
import { HarnessFixture } from '#/fake-engine';

// --- [OPERATIONS] ----------------------------------------------------------------------

const uiFor = (nouns: Parameters<typeof HarnessFixture.host>[0], observedTheme = MutableRef.make<makeUi['ThemeObservation']>([0, Option.none()])) => Effect.map(makeUi(HarnessFixture.host(nouns), { observedTheme, run: Effect.runPromise }), ({ service }) => service);

// --- [TESTS] ---------------------------------------------------------------------------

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

    it.effect('restores nested previews in LIFO order and finally restores the baseline', () =>
        Effect.gen(function* () {
            const events = MutableRef.make(Chunk.empty<ThemeSetArgs>());
            const ui = yield* uiFor({
                theme: {
                    set: (attributes) => {
                        MutableRef.update(events, Chunk.append(attributes));
                        return Promise.resolve({ isDrawn: true, requestId: 'theme' });
                    },
                },
            });
            yield* ui.theme.set({ backdrop: { scene: 'base' } });
            yield* Effect.scoped(
                Effect.gen(function* () {
                    yield* ui.theme.preview({ backdrop: { scene: 'outer' } });
                    yield* Effect.scoped(ui.theme.preview({ backdrop: { scene: 'inner' } }));

                    expect(Chunk.toReadonlyArray(events.current)).toStrictEqual(['base', 'outer', 'inner', 'outer'].map((scene) => ({ backdrop: { scene } })));
                }),
            );

            expect(Chunk.toReadonlyArray(events.current)).toStrictEqual(['base', 'outer', 'inner', 'outer', 'base'].map((scene) => ({ backdrop: { scene } })));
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

    it.effect('recomputes decorations against a concurrently edited draft and stops when accepted', () =>
        Effect.gen(function* () {
            const paints = MutableRef.make(Chunk.empty<unknown>());
            const ui = yield* uiFor({
                prompt: {
                    read: () => Promise.resolve({ text: 'red', cursor: 3 }),
                    paint: (request) => {
                        MutableRef.update(paints, Chunk.append(request));
                        return Promise.resolve(request.text === 'red' ? { text: 'orange', cursor: 6, isPainted: false } : { text: 'orange', cursor: 6, isPainted: true });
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

    it.effect('bounds draft repaint attempts when every response races a new text revision', () =>
        Effect.gen(function* () {
            const requested = MutableRef.make(Chunk.empty<string>());
            const ui = yield* uiFor({
                prompt: {
                    read: () => Promise.resolve({ text: 'revision-0', cursor: 0 }),
                    paint: (request) => {
                        MutableRef.update(requested, Chunk.append(request.text ?? ''));
                        return Promise.resolve({ text: `revision-${Chunk.size(requested.current)}`, cursor: 0, isPainted: false });
                    },
                },
            });

            expect(yield* ui.draft.paint(() => [])).toStrictEqual({ text: 'revision-9', cursor: 0, isPainted: false });
            expect(Chunk.toReadonlyArray(requested.current)).toStrictEqual(Array.makeBy(9, (i) => `revision-${i}`));
        }),
    );
});
