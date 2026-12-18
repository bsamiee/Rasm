import { describe, expect, it } from '@effect/vitest';
import { Engine } from '@rasm/claude-harness/session/engine';
import { Chunk, Effect, FiberDiagnostics, HashSet, MutableRef, Option, Ref, SubscriptionRef } from 'effect';
import { HarnessFixture } from '#/fake-engine';

// --- [TESTS] ---------------------------------------------------------------------------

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
