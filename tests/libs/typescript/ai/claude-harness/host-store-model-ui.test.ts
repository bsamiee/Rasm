import { Buffer } from 'node:buffer';
import { it, expect, describe } from '@effect/vitest';
import { makeModel } from '@rasm/claude-harness/host/model';
import { makeStore } from '@rasm/claude-harness/host/store';
import { makeUi } from '@rasm/claude-harness/host/ui';
import { Engine } from '@rasm/claude-harness/session/engine';
import { Ui } from '@rasm/claude-harness/session/ui';
import type { StoreCondition, StoreSetResult, ThemeSetArgs } from 'claude-code';
import { Array, Clock, Duration, Chunk, Effect, Fiber, FiberDiagnostics, HashSet, MutableRef, Option, Ref, Schedule, Schema, SubscriptionRef, UndefinedOr } from 'effect';
import { TestClock } from 'effect/testing';
import { HarnessFixture } from '#/fixture';

// --- [OPERATIONS] ----------------------------------------------------------------------

const uiFor = (nouns: Parameters<typeof HarnessFixture.host>[0], observedTheme = MutableRef.make<makeUi['ThemeObservation']>([0, Option.none()])) => Effect.map(makeUi(HarnessFixture.host(nouns), { observedTheme, run: Effect.runPromise }), ({ service }) => service);

// --- [TESTS] ---------------------------------------------------------------------------

describe('Store', () => {
    it.effect('recomputes a conflicting update against the winning write', () =>
        Effect.gen(function* () {
            const backing = HarnessFixture.store({ total: { value: 7, version: 1 } });
            const original = backing.noun.set;
            const attempts = MutableRef.make(Chunk.empty<number>());
            const competing = new Map([[1, (key: string) => backing.put(key, 19)]]);
            function set(key: string, value: unknown): Promise<void>;
            function set(key: string, value: unknown, options: StoreCondition): Promise<StoreSetResult>;
            function set(key: string, value: unknown, options?: StoreCondition): Promise<void | StoreSetResult> {
                return UndefinedOr.match(options, {
                    onUndefined: () => original(key, value),
                    onDefined: (condition) => {
                        MutableRef.update(attempts, Chunk.append(condition.ifVersion));
                        competing.get(Chunk.size(attempts.current))?.(key);
                        return original(key, value, condition);
                    },
                });
            }
            const store = makeStore(HarnessFixture.host({ store: { ...backing.noun, set } }));
            const update = yield* Effect.forkChild(
                store.update('total', Schema.Int, {
                    compute: (current) => Option.map(current, (total) => total + 5),
                    schedule: Schedule.spaced('100 millis'),
                }),
            );
            yield* TestClock.adjust('100 millis');

            expect(yield* Fiber.join(update)).toStrictEqual(Option.some(24));
            expect(yield* store.get('total', Schema.Int)).toStrictEqual(Option.some(24));
            expect(Chunk.toReadonlyArray(attempts.current)).toStrictEqual([1, 2]);
        }),
    );

    it.effect('rejects a stored value outside the caller schema without changing it', () =>
        Effect.gen(function* () {
            const backing = HarnessFixture.store({ total: { value: 'seven', version: 3 } });
            const store = makeStore(HarnessFixture.host({ store: backing.noun }));
            const failure = yield* Effect.flip(store.update('total', Schema.Int, () => Option.some(9)));

            expect(failure.reason._tag).toBe('InvalidReply');
            expect(backing.read('total')).toStrictEqual({ value: 'seven', version: 3 });
        }),
    );

    it.effect('expires a held lock at its TTL and preserves the replacement during the original release', () =>
        Effect.gen(function* () {
            const backing = HarnessFixture.store();
            const now = yield* Clock.clockWith((clock) => Effect.succeed(clock.currentTimeMillisUnsafe.bind(clock)));
            const store = makeStore(HarnessFixture.host({ store: backing.noun, clock: { now: () => Promise.resolve(now()) } }));
            const acquired = yield* Effect.scoped(
                Effect.gen(function* () {
                    expect(yield* store.withLock('lease', { owner: 'first', ttl: Duration.seconds(3) })).toBe(true);
                    expect(yield* Effect.scoped(store.withLock('lease', { owner: 'second', ttl: Duration.seconds(8) }))).toBe(false);

                    yield* TestClock.adjust('3 seconds');

                    expect(yield* store.withLock('lease', { owner: 'second', ttl: Duration.seconds(8) })).toBe(true);

                    const replacement = backing.put('lease', { owner: 'third', expiresAtMs: 17_000 });
                    return replacement;
                }),
            );

            expect(backing.read('lease')).toStrictEqual({ value: { owner: 'third', expiresAtMs: 17_000 }, version: acquired });
        }),
    );

    it.effect.each([
        { held: { owner: 'gone', expiresAtMs: 20_000 }, isAlive: false, wanted: true },
        { held: { owner: 'present', expiresAtMs: 20_000 }, isAlive: true, wanted: false },
        { held: { damaged: 'lease' }, isAlive: true, wanted: true },
    ])('reclaims only dead or malformed leases: $held', ({ held, isAlive, wanted }) =>
        Effect.gen(function* () {
            const backing = HarnessFixture.store({ lease: { value: held, version: 2 } });
            const store = makeStore(HarnessFixture.host({ store: backing.noun, clock: { now: () => Promise.resolve(100) } }));
            const acquired = yield* Effect.scoped(
                Effect.gen(function* () {
                    const got = yield* store.withLock('lease', { owner: 'next', ttl: Duration.seconds(5), isAlive: () => Effect.succeed(isAlive) });

                    expect(backing.read('lease').value).toStrictEqual(wanted ? { owner: 'next', expiresAtMs: 5100 } : held);

                    return got;
                }),
            );

            expect(acquired).toBe(wanted);
            expect(backing.read('lease').value).toStrictEqual(wanted ? undefined : held);
        }),
    );
});

describe('Model', () => {
    const shape = Schema.Struct({ colors: Schema.Array(Schema.Struct({ name: Schema.String.check(Schema.isMinLength(3), Schema.isMaxLength(8)) })) });

    it.effect.each([
        { text: '{"colors":[{"name":"blue"}]}', applied: true },
        { text: '\n```json\n{"colors":[{"name":"blue"}]}\n```\n', applied: false },
        { text: 'The selected value is:\n```json\n{"colors":[{"name":"blue"}]}\n```\nDone.', applied: false },
        { text: '```json\r\n{"colors":[{"name":"blue"}]}\r\n```\nNotes:\n```text\nDraft\n```', applied: false },
    ])('decodes plain and unapplied fenced JSON: $text', ({ text, applied }) =>
        Effect.gen(function* () {
            const requests = MutableRef.make(Chunk.empty<unknown>());
            const model = makeModel(
                HarnessFixture.host({
                    model: {
                        complete: (request) => {
                            MutableRef.update(requests, Chunk.append(request.schema));
                            return Promise.resolve(HarnessFixture.answer(text, applied));
                        },
                    },
                }),
            );
            const reply = yield* model.completeJson({ model: 'sample-model', prompt: 'Choose a color.', schema: shape });

            expect(reply).toMatchObject({ _tag: 'Answered', value: { colors: [{ name: 'blue' }] }, model: Option.some('sample-model'), isSchemaApplied: Option.some(applied) });
            expect(Chunk.toReadonlyArray(requests.current)).toHaveLength(1);
            expect(Chunk.toReadonlyArray(requests.current)[0]).toMatchObject({ type: 'object', properties: { colors: { type: 'array', items: { type: 'object', properties: { name: { type: 'string' } } } } } });
            expect(Chunk.toReadonlyArray(requests.current)[0]).not.toHaveProperty('properties.colors.items.properties.name.minLength');
            expect(Chunk.toReadonlyArray(requests.current)[0]).not.toHaveProperty('properties.colors.items.properties.name.maxLength');
        }),
    );

    it.effect.each([
        { text: '{"colors":[{"name":"a"}]}', applied: false },
        { text: '```json\n{"colors":[{"name":"blue"}]}\n```', applied: true },
    ])('refuses malformed or schema-invalid answers: $text', ({ text, applied }) =>
        Effect.gen(function* () {
            const model = makeModel(HarnessFixture.host({ model: { complete: () => Promise.resolve(HarnessFixture.answer(text, applied)) } }));
            const reply = yield* model.completeJson({ model: 'sample-model', prompt: 'Choose a color.', schema: shape });

            expect(reply).toMatchObject({ _tag: 'InvalidJson', rawText: text });
        }),
    );

    it.effect.each([
        { raw: 'warm', expected: Option.some('warm') },
        { raw: 'WARM', expected: Option.none() },
    ])('classifies only exact members of the offered labels: $raw', ({ raw, expected }) =>
        Effect.gen(function* () {
            const model = makeModel(HarnessFixture.host({ model: { classify: () => Promise.resolve(raw) } }));

            expect(yield* model.classify('orange', ['cool', 'warm'])).toStrictEqual(expected);
        }),
    );
});

describe(Ui, () => {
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

    it('encodes raster cells as little-endian row-major glyph and color triplets', () => {
        const cells = [{ glyph: 'A' }, { glyph: 'B', foreground: 0x11_22_33 }, { glyph: 'C', background: 0x44_55_66 }, { glyph: 'D', foreground: 0x11_22_33, background: 0x44_55_66 }];
        const raster = Ui.paint({ key: 'sample', columns: 2, rows: 2 }, (col, row) => Option.getOrThrow(Array.get(cells, row * 2 + col)));
        const view = Buffer.from(raster.cells, 'base64');

        expect(view.toString('hex')).toBe('410000000000000100000001420000003322110000000001430000000000000166554400440000003322110066554400');
    });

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

describe(Engine, () => {
    it.effect('recovers a completion that arrives inside the spawn call before a waiter can exist', () =>
        Effect.gen(function* () {
            const completions: Parameters<typeof HarnessFixture.engine>[1] = { waiters: new Map(), early: new Map(), inFlightSpawns: MutableRef.make(0) };
            const host = HarnessFixture.host({
                agent: {
                    spawn: () => {
                        expect(MutableRef.get(completions.inFlightSpawns)).toBe(1);
                        expect(completions.waiters.has('color-worker')).toBe(false);

                        completions.early.set('color-worker', { answer: 'Blue', reason: 'answer' });
                        return Promise.resolve({ agentId: 'color-worker', model: 'sample-model' });
                    },
                },
            });
            const diagnostics = yield* FiberDiagnostics.make();
            const outcome = yield* Effect.scoped(
                Effect.gen(function* () {
                    const { service } = yield* HarnessFixture.engine(host, completions);
                    return yield* service.agent.run({ prompt: 'Name a color.' });
                }),
            ).pipe(Effect.withSupervisor(diagnostics));

            expect(outcome).toStrictEqual({ agentId: 'color-worker', model: 'sample-model', answer: 'Blue', reason: 'answer' });
            expect(completions.early.size).toBe(0);
            expect(completions.waiters.size).toBe(0);
            expect(MutableRef.get(completions.inFlightSpawns)).toBe(0);
            expect(yield* FiberDiagnostics.snapshot(diagnostics)).toStrictEqual([]);
        }),
    );

    it.effect('routes messages to a draft, a running transcript, or an idle named agent according to the turn state', () =>
        Effect.gen(function* () {
            const events = MutableRef.make(Chunk.empty<unknown>());
            const host = HarnessFixture.host({
                prompt: {
                    submit: (args) => {
                        MutableRef.update(events, Chunk.append({ submit: args }));
                        return Promise.resolve({ text: args.text });
                    },
                },
                session: {
                    append: (args) => {
                        MutableRef.update(events, Chunk.append({ append: args }));
                        return Promise.resolve({ message: args.message, uuid: 'row-12' });
                    },
                    send: (args) => {
                        MutableRef.update(events, Chunk.append({ send: args }));
                        return Promise.resolve({ isDelivered: true });
                    },
                },
            });
            const { service, turns } = yield* HarnessFixture.engine(host);
            const main = Option.none<string>();
            const agent = Option.some('color-worker');
            yield* service.deliver(Engine.Delivery.Message({ text: 'draft', agent: main }));
            yield* service.deliver(Engine.Delivery.Message({ text: 'idle', agent }));
            yield* SubscriptionRef.set(turns, HashSet.make(main, agent));
            yield* service.deliver(Engine.Delivery.Message({ text: 'main running', agent: main }));
            yield* service.deliver(Engine.Delivery.Message({ text: 'agent running', agent }));

            expect(Chunk.toReadonlyArray(events.current)).toStrictEqual([
                { submit: { text: 'draft' } },
                { send: { to: { agentId: 'color-worker' }, text: 'idle' } },
                { append: { message: { type: 'user', content: [{ type: 'text', text: 'main running' }] } } },
                { append: { agentId: 'color-worker', message: { type: 'user', content: [{ type: 'text', text: 'agent running' }] } } },
            ]);
        }),
    );

    it.effect('only invalidates changed bands and clears removed rows including on disposal', () =>
        Effect.gen(function* () {
            const events = MutableRef.make(Chunk.empty<unknown>());
            const host = HarnessFixture.host({
                ui: {
                    invalidate: (name) => {
                        MutableRef.update(events, Chunk.append({ invalidated: name }));
                    },
                    notify: (text, options) => {
                        MutableRef.update(events, Chunk.append({ notify: text, key: options?.key }));
                        return Promise.resolve({ isSent: true, channel: 'client' });
                    },
                    cancelNotify: (key) => {
                        MutableRef.update(events, Chunk.append({ canceled: key }));
                        return Promise.resolve({ isSent: true });
                    },
                },
            });
            yield* Effect.scoped(
                Effect.gen(function* () {
                    const { service, band } = yield* HarnessFixture.engine(host);
                    yield* service.deliver(Engine.Delivery.Band({ group: 'colors', rows: { red: 'Red', blue: 'Blue' } }));

                    expect(Chunk.toReadonlyArray(events.current)).toStrictEqual([{ invalidated: 'ui.render' }, { notify: 'Red', key: 'red' }, { notify: 'Blue', key: 'blue' }]);

                    yield* service.deliver(Engine.Delivery.Band({ group: 'colors', rows: { red: 'Red', blue: 'Blue' } }));

                    expect(Chunk.toReadonlyArray(events.current)).toHaveLength(3);

                    yield* service.deliver(Engine.Delivery.Band({ group: 'colors', rows: { red: 'Ruby', blue: 'Blue' } }));

                    expect([Chunk.toReadonlyArray(events.current).slice(3), yield* Ref.get(band)]).toStrictEqual([[{ invalidated: 'ui.render' }], { colors: { red: 'Ruby', blue: 'Blue' } }]);

                    yield* service.deliver(Engine.Delivery.Band({ group: 'colors', rows: { red: 'Ruby', green: 'Green' } }));

                    expect([Chunk.toReadonlyArray(events.current).slice(4), yield* Ref.get(band)]).toStrictEqual([[{ invalidated: 'ui.render' }, { notify: 'Green', key: 'green' }, { canceled: 'blue' }], { colors: { red: 'Ruby', green: 'Green' } }]);
                }),
            );

            expect(Chunk.toReadonlyArray(events.current).slice(7)).toStrictEqual([{ invalidated: 'ui.render' }, { canceled: 'red' }, { canceled: 'green' }]);
        }),
    );
});
