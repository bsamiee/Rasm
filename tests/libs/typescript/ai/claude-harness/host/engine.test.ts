import { describe, expect, it } from '@effect/vitest';
import { assertDefined } from '@effect/vitest/utils';
import { HarnessError } from '@rasm/claude-harness/errors';
import { Engine } from '@rasm/claude-harness/session/engine';
import { Chunk, Effect, HashSet, MutableRef, Option, Ref, SubscriptionRef } from 'effect';
import { FakeEngine } from '#/fake-engine';

// --- [TESTS] ---------------------------------------------------------------------------

describe(Engine, () => {
    it.effect('submits a message to an idle session, sends it to an idle agent, and appends it to a running turn of either', () =>
        Effect.gen(function* () {
            const events = MutableRef.make(Chunk.empty<unknown>());
            const host = FakeEngine.make({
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
            const { service, turns } = yield* FakeEngine.engine(host);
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

    it.effect.each([
        { running: false, agent: Option.none<string>(), reason: { _tag: 'Refused', event: 'prompt.submit', detail: 'busy' } },
        { running: false, agent: Option.some('worker'), reason: { _tag: 'Refused', event: 'session.send', detail: 'stopped' } },
        { running: true, agent: Option.none<string>(), reason: { _tag: 'Refused', event: 'session.append', detail: 'readonly' } },
    ])('fails a message the host turns away, with the answer of $reason.event', ({ running, agent, reason }) =>
        Effect.gen(function* () {
            const host = FakeEngine.make({ prompt: { submit: () => Promise.resolve({ drop: 'busy' }) }, session: { send: () => Promise.resolve({ isDelivered: false, reason: 'stopped' }), append: () => Promise.resolve({ deny: 'readonly' }) } });
            const { service, turns } = yield* FakeEngine.engine(host);
            yield* SubscriptionRef.set(turns, running ? HashSet.make(agent) : HashSet.empty());

            expect((yield* Effect.flip(service.deliver(Engine.Delivery.Message({ text: 'draft', agent })))).reason).toStrictEqual(reason);
        }),
    );

    it.effect('refuses band rows where the mod declares no band', () =>
        Effect.gen(function* () {
            const { service } = yield* FakeEngine.engine(FakeEngine.make(), { withBand: false });

            expect(yield* Effect.flip(service.deliver(Engine.Delivery.Band({ group: 'colors', rows: { red: 'Red' } })))).toMatchObject({ reason: { _tag: 'Unconfigured' } });
        }),
    );

    it.effect('redraws a band only as its rows change, notifies of added rows, and cancels removed ones, on disposal too', () =>
        Effect.gen(function* () {
            const events = MutableRef.make(Chunk.empty<unknown>());
            const host = FakeEngine.make({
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
                    const { service, band } = yield* FakeEngine.engine(host);
                    const held = yield* Effect.fromOption(band);
                    yield* service.deliver(Engine.Delivery.Band({ group: 'colors', rows: { red: 'Red', blue: 'Blue' } }));

                    expect(Chunk.toReadonlyArray(events.current)).toStrictEqual([{ invalidated: 'ui.render' }, { notify: 'Red', key: 'red' }, { notify: 'Blue', key: 'blue' }]);

                    yield* service.deliver(Engine.Delivery.Band({ group: 'colors', rows: { red: 'Red', blue: 'Blue' } }));

                    expect(Chunk.toReadonlyArray(events.current)).toHaveLength(3);

                    yield* service.deliver(Engine.Delivery.Band({ group: 'colors', rows: { red: 'Ruby', blue: 'Blue' } }));

                    expect([Chunk.toReadonlyArray(events.current).slice(3), yield* Ref.get(held)]).toStrictEqual([[{ invalidated: 'ui.render' }], { colors: { red: 'Ruby', blue: 'Blue' } }]);

                    yield* service.deliver(Engine.Delivery.Band({ group: 'colors', rows: { red: 'Ruby', green: 'Green' } }));

                    expect([Chunk.toReadonlyArray(events.current).slice(4), yield* Ref.get(held)]).toStrictEqual([[{ invalidated: 'ui.render' }, { notify: 'Green', key: 'green' }, { canceled: 'blue' }], { colors: { red: 'Ruby', green: 'Green' } }]);
                }),
            );

            expect(Chunk.toReadonlyArray(events.current).slice(7)).toStrictEqual([{ invalidated: 'ui.render' }, { canceled: 'red' }, { canceled: 'green' }]);
        }),
    );

    it.effect.each<{ readonly env: Readonly<Record<string, string | undefined>>; readonly settings: Readonly<Record<string, unknown>>; readonly expected: { readonly isEnabled: boolean; readonly directory: Option.Option<string> } }>([
        { env: { CLAUDE_CODE_SAFE_MODE: '1', CLAUDE_CODE_DISABLE_AUTO_MEMORY: '0' }, settings: { autoMemoryEnabled: true, autoMemoryDirectory: '/mem' }, expected: { isEnabled: false, directory: Option.some('/mem') } },
        { env: { CLAUDE_CODE_DISABLE_AUTO_MEMORY: '1' }, settings: { autoMemoryEnabled: true }, expected: { isEnabled: false, directory: Option.none() } },
        { env: { CLAUDE_CODE_DISABLE_AUTO_MEMORY: '0' }, settings: { autoMemoryEnabled: false, autoMemoryDirectory: 42 }, expected: { isEnabled: true, directory: Option.none() } },
        { env: {}, settings: { autoMemoryEnabled: false }, expected: { isEnabled: false, directory: Option.none() } },
        { env: {}, settings: {}, expected: { isEnabled: true, directory: Option.none() } },
    ])('reads auto memory as $expected.isEnabled from $env before $settings', ({ env, settings, expected }) =>
        Effect.gen(function* () {
            const { service } = yield* FakeEngine.engine(FakeEngine.make({ env: { get: (key) => Promise.resolve(env[key]) }, settings: { read: (args) => Promise.resolve(args?.key === undefined ? settings : settings[args.key]) } }));

            expect(yield* service.autoMemory).toStrictEqual(expected);
        }),
    );

    it.effect.each([
        { session: 'on a surface', surfaces: () => Promise.resolve(['terminal'] as const), to: 'transcript' },
        { session: 'without a surface', surfaces: () => Promise.resolve([]), to: 'debug' },
        { session: 'whose surfaces cannot be read', surfaces: () => Promise.reject(new Error('unavailable')), to: 'debug' },
    ])('prints to the $to log of a session $session', ({ surfaces, to }) =>
        Effect.gen(function* () {
            const logged = MutableRef.make(Chunk.empty<readonly [string, unknown]>());
            const { service } = yield* FakeEngine.engine(
                FakeEngine.make({
                    session: { surfaces },
                    ui: {
                        log: (text, options) => {
                            MutableRef.update(logged, Chunk.append([text, options?.to] as const));
                        },
                    },
                }),
            );
            yield* service.deliver(Engine.Delivery.Transcript({ text: 'cobalt' }));

            expect(Chunk.toReadonlyArray(logged.current)).toStrictEqual([['cobalt', to]]);
        }),
    );

    it.effect.each<{ readonly query: Parameters<Engine['Service']['messages']>[0]; readonly asked: unknown }>([
        { query: undefined, asked: undefined },
        { query: { id: 'msg-1' }, asked: { id: 'msg-1' } },
        { query: { agent: 'w1', range: { _tag: 'Last', count: 5 } }, asked: { agentId: 'w1', last: 5 } },
        { query: { range: { _tag: 'After', uuid: 'u-9' } }, asked: { after: 'u-9' } },
    ])('asks the host for the messages of $query as $asked', ({ query, asked }) =>
        Effect.gen(function* () {
            const queries = MutableRef.make(Chunk.empty<unknown>());
            const { service } = yield* FakeEngine.engine(
                FakeEngine.make({
                    session: {
                        messages: (args) => {
                            MutableRef.update(queries, Chunk.append(args));
                            return Promise.resolve([]);
                        },
                    },
                }),
            );

            expect(yield* service.messages(query)).toStrictEqual([]);
            expect(Chunk.toReadonlyArray(queries.current)).toStrictEqual([asked]);
        }),
    );

    it.effect('fails where the host denies reading messages', () =>
        Effect.gen(function* () {
            const { service } = yield* FakeEngine.engine(FakeEngine.make({ session: { messages: () => Promise.resolve({ deny: 'blocked' }) } }));

            expect((yield* Effect.flip(service.messages())).reason).toStrictEqual({ _tag: 'Refused', event: 'session.messages', detail: 'blocked' });
        }),
    );

    it.effect('holds the session open until detached work ends, and prints why it failed', () =>
        Effect.gen(function* () {
            const waited = MutableRef.make(Chunk.empty<{ readonly label: string | undefined; readonly promise: PromiseLike<unknown> }>());
            const logged = MutableRef.make(Chunk.empty<string>());
            const { service } = yield* FakeEngine.engine(
                FakeEngine.make({
                    session: {
                        surfaces: () => Promise.resolve(['terminal']),
                        waitUntil: (promise, options) => {
                            MutableRef.update(waited, Chunk.append({ label: options?.label, promise }));
                        },
                    },
                    ui: {
                        log: (text) => {
                            MutableRef.update(logged, Chunk.append(text));
                        },
                    },
                }),
            );
            const failure = HarnessError.of({ _tag: 'Failed', event: 'session.detach' }, 'boom');
            yield* service.detach('sync', failure);
            const recorded = Chunk.toReadonlyArray(waited.current);

            expect(recorded.map(({ label }) => label)).toStrictEqual(['sync']);

            const [first] = recorded;
            assertDefined(first);
            yield* Effect.promise(() => first.promise);

            expect(Chunk.toReadonlyArray(logged.current)).toStrictEqual([`sync failed: ${failure.message}`]);
        }),
    );
});
