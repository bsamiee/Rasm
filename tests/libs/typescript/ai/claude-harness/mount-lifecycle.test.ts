import { describe, expect, it } from '@effect/vitest';
import { HarnessError } from '@rasm/claude-harness/errors';
import { mount } from '@rasm/claude-harness/mount';
import type { Args, EngineInterface, EventName, EventResult, Frozen, ModelCompleteInput, On, TurnStepChunk, TurnStepResult } from 'claude-code';
import { Channel, Chunk, Effect, Function, Layer, MutableRef, Number, Option, Predicate, Record, Schema, Stream } from 'effect';
import { HarnessFixture } from '#/fixture';

// --- [OPERATIONS] ----------------------------------------------------------------------

const meta = <N extends EventName>(event: N, plugin: string) => ({
    event,
    signal: new AbortController().signal,
    origin: { plugin, tier: 'core' as const },
    budget: { ms: 0, remainingMs: Infinity },
    trace: [],
});
const promptInput = (text: string): Args<'prompt.submit'> => ({ text, wait: true, origin: { kind: 'composer' } });
const toolCore = () => ({ result: { marker: 'unexpected' } });
const offerCore = () => ({ isOffered: true });

const driver = ($: EngineInterface = HarnessFixture.host()) => {
    const hooks = new Map<string, readonly { readonly matcher: unknown; readonly hook: unknown }[]>();
    const invoke = <N extends 'session.end' | 'prompt.submit' | 'model.complete' | 'classic.Stop' | 'command.run' | 'tool.run' | 'agent.offer'>(
        event: N,
        input: Frozen<Args<N>>,
        { core, plugin = 'engine' }: { readonly core: (e: Frozen<Args<N>>) => EventResult<N> | Promise<EventResult<N>>; readonly plugin?: string },
    ) => {
        type Continue = (e: Frozen<Args<N>>) => Promise<unknown>;
        const chain = (hooks.get(event) ?? []).reduceRight<Continue>(
            (next, entry) => (e) => {
                const matched =
                    Predicate.isReadonlyObject(entry.matcher) &&
                    Predicate.isObjectKeyword(e) &&
                    Record.toEntries(entry.matcher).every(([key, rule]) => {
                        const value: unknown = Reflect.get(e, key);
                        return rule instanceof RegExp ? Predicate.isString(value) && rule.test(value) : value === rule;
                    });
                return matched ? Promise.resolve(Reflect.apply(Option.liftPredicate(entry.hook, Predicate.isFunction).pipe(Option.getOrThrowWith(() => new TypeError(`Non-callable hook registered for ${event}`))), undefined, [$, e, Object.assign(next, meta(event, plugin))])) : next(e);
            },
            (e) => Promise.resolve(core(e)),
        );
        return chain(input);
    };
    const closed = MutableRef.make(false);
    const end = (reason: Args<'session.end'>['reason'] = 'unload') =>
        invoke('session.end', { reason, sessionId: 'sample-session', resume: { id: 'sample-session' } }, { core: (e) => ({ sessionId: e.sessionId }) }).then((value) => {
            MutableRef.set(closed, reason === 'unload');
            return value;
        });
    return {
        on: ((event: string, matcher: unknown, hook?: unknown) => {
            hooks.set(event, [...(hooks.get(event) ?? []), { matcher: hook === undefined ? {} : matcher, hook: hook ?? matcher }]);
            return { catch: Function.constVoid };
        }) satisfies On,
        invoke,
        end,
        close: () => (MutableRef.get(closed) ? Promise.resolve(undefined) : end()),
        prompt: (text: string) => invoke('prompt.submit', promptInput(text), { core: (e) => ({ text: e.text }) }),
        step: (input: Args<'turn.step'>, core: (() => AsyncGenerator<TurnStepChunk, TurnStepResult>) & ReturnType<typeof meta<'turn.step'>>) => {
            const hook = Option.liftPredicate(hooks.get('turn.step')?.[0]?.hook, Predicate.isFunction).pipe(Option.getOrThrowWith(() => new TypeError('No turn.step hook registered')));
            const iterator = Option.liftPredicate(Reflect.apply(hook, undefined, [$, input, core]), (value): value is { readonly next: () => unknown } => Predicate.hasProperty(value, 'next') && Predicate.isFunction(value.next)).pipe(Option.getOrThrowWith(() => new TypeError('Hook returned no async iterator')));
            const { next } = iterator;
            return {
                next: () => Promise.resolve(Reflect.apply(next, iterator, [])),
            };
        },
    };
};

const mounted = (h: ReturnType<typeof driver>) => Effect.acquireRelease(Effect.succeed(h), () => Effect.promise(() => h.close()));

// --- [TESTS] ---------------------------------------------------------------------------

describe('mounted lifecycle', () => {
    it.effect('starts lazily, shares one runtime, keeps it through clear/resume and disposes on unload', () =>
        Effect.gen(function* () {
            const h = yield* mounted(driver());
            const events = MutableRef.make(Chunk.empty<string>());
            const layer = Layer.effectDiscard(
                Effect.acquireRelease(
                    Effect.sync(() => {
                        MutableRef.update(events, Chunk.append('open'));
                    }),
                    () =>
                        Effect.sync(() => {
                            MutableRef.update(events, Chunk.append('close'));
                        }),
                ),
            );
            mount(h.on, { layer, hooks: { 'prompt.submit': (e, next) => next({ ...e, text: e.text.toUpperCase() }) } });

            expect(Chunk.toReadonlyArray(events.current)).toStrictEqual([]);
            expect([yield* Effect.promise(() => Promise.all([h.prompt('red'), h.prompt('blue')])), Chunk.toReadonlyArray(events.current)]).toStrictEqual([[{ text: 'RED' }, { text: 'BLUE' }], ['open']]);

            yield* Effect.promise(() => h.end('clear'));
            yield* Effect.promise(() => h.end('resume'));

            expect(yield* Effect.promise(() => h.prompt('green'))).toStrictEqual({ text: 'GREEN' });
            expect(Chunk.toReadonlyArray(events.current)).toStrictEqual(['open']);

            yield* Effect.promise(() => h.end('unload'));

            expect(Chunk.toReadonlyArray(events.current)).toStrictEqual(['open', 'close']);
        }),
    );

    it.effect('rolls back initialization after a failed layer and permits the next dispatch to start again', () =>
        Effect.gen(function* () {
            const h = yield* mounted(driver());
            const starts = MutableRef.make(0);
            const layer = Layer.effectDiscard(HarnessError.of({ _tag: 'Failed', event: 'fixture.start' }, 'fixture').pipe(Effect.when(Effect.sync(() => MutableRef.updateAndGet(starts, Number.increment) === 1)), Effect.asVoid));
            mount(h.on, { layer, hooks: { 'prompt.submit': (e, next) => next({ ...e, text: 'ready' }) } });
            const failed = yield* Effect.result(Effect.tryPromise({ try: () => h.prompt('first'), catch: (cause): HarnessError => (Schema.is(HarnessError)(cause) ? cause : HarnessError.of({ _tag: 'Failed', event: 'fixture.unexpected' }, 'fixture', cause)) }));

            expect(failed).toMatchObject({ _tag: 'Failure', failure: { reason: { _tag: 'Failed', event: 'fixture.start' } } });
            expect(yield* Effect.promise(() => h.prompt('second'))).toStrictEqual({ text: 'ready' });
            expect(MutableRef.get(starts)).toBe(2);
        }),
    );

    it.effect('skips own model callbacks but rewrites an externally dispatched completion', () =>
        Effect.gen(function* () {
            const h = yield* mounted(driver());
            const requests = MutableRef.make(Chunk.empty<string>());
            const observed = MutableRef.make(Chunk.empty<string>());
            mount(h.on, {
                hooks: {
                    'model.complete': (e, next) =>
                        Effect.sync(() => {
                            MutableRef.update(observed, Chunk.append(e.prompt));
                        }).pipe(Effect.andThen(next({ ...e, prompt: 'changed' }))),
                },
            });
            const complete = (e: Frozen<ModelCompleteInput>) => {
                MutableRef.update(requests, Chunk.append(e.prompt));
                return Promise.resolve({ value: HarnessFixture.answer(e.prompt) });
            };
            const input = { model: 'sample-model', prompt: 'original' };
            yield* Effect.promise(() => h.invoke('model.complete', input, { core: complete, plugin: 'sample' }));
            yield* Effect.promise(() => h.invoke('model.complete', input, { core: complete }));

            expect(Chunk.toReadonlyArray(observed.current)).toStrictEqual(['original']);
            expect(Chunk.toReadonlyArray(requests.current)).toStrictEqual(['original', 'changed']);
        }),
    );

    it.effect('recovers a hook error before next executes, but cannot substitute a fallback after next', () =>
        Effect.gen(function* () {
            const h = yield* mounted(driver());
            const forwarded = MutableRef.make(Chunk.empty<string>());
            mount(h.on, {
                hooks: {
                    'prompt.submit': {
                        run: (e, next) => (e.text === 'before' ? HarnessError.of({ _tag: 'Failed', event: 'fixture.before' }, 'fixture').pipe(Effect.andThen(next(e))) : next(e).pipe(Effect.andThen(HarnessError.of({ _tag: 'Failed', event: 'fixture.after' }, 'fixture')))),
                        onError: () => ({ text: 'fallback' }),
                    },
                },
            });
            const core = (e: Frozen<Args<'prompt.submit'>>) => {
                MutableRef.update(forwarded, Chunk.append(e.text));
                return Promise.resolve({ text: e.text });
            };

            expect(yield* Effect.promise(() => h.invoke('prompt.submit', promptInput('before'), { core }))).toStrictEqual({ text: 'fallback' });

            const after = yield* Effect.result(Effect.tryPromise({ try: () => h.invoke('prompt.submit', promptInput('after'), { core }), catch: (cause): HarnessError => (Schema.is(HarnessError)(cause) ? cause : HarnessError.of({ _tag: 'Failed', event: 'fixture.unexpected' }, 'fixture', cause)) }));

            expect(after).toMatchObject({ _tag: 'Failure', failure: { reason: { _tag: 'Failed', event: 'fixture.after' } } });
            expect(Chunk.toReadonlyArray(forwarded.current)).toStrictEqual(['after']);
        }),
    );

    it.effect('coalesces repeated stop blocks, ignores already-active stops, and clears the history on reset', () =>
        Effect.gen(function* () {
            const h = yield* mounted(driver());
            mount(h.on, { hooks: { 'classic.Stop': () => Effect.succeed({ block: 'review pending' }) } });
            const input = { hook_event_name: 'Stop', session_id: 's', transcript_path: '/fixture/transcript.jsonl', cwd: '/fixture', stop_hook_active: false } as const;
            const stop = (active = false) => h.invoke('classic.Stop', { ...input, stop_hook_active: active }, { core: () => ({}) });

            expect(yield* Effect.promise(() => stop(true))).toStrictEqual({});
            expect(yield* Effect.promise(() => stop())).toStrictEqual({ block: 'review pending' });
            expect(yield* Effect.promise(() => stop())).toStrictEqual({});

            yield* Effect.promise(() => h.end('clear'));

            expect(yield* Effect.promise(() => stop())).toStrictEqual({ block: 'review pending' });
        }),
    );
});

describe('mounted declarations', () => {
    it.effect('registers command aliases, runs the declared handler and disposes its host registration', () =>
        Effect.gen(function* () {
            const registrations = MutableRef.make(Chunk.empty<unknown>());
            const disposed = MutableRef.make(Chunk.empty<string>());
            const h = yield* mounted(
                driver(
                    HarnessFixture.host({
                        command: {
                            register: (spec) => {
                                MutableRef.update(registrations, Chunk.append(spec));
                                return Promise.resolve({
                                    command: 'tint',
                                    dispose: () => {
                                        MutableRef.update(disposed, Chunk.append(spec.name));
                                        return Promise.resolve();
                                    },
                                });
                            },
                        },
                    }),
                ),
            );
            mount(h.on, { commands: { tint: { description: 'Choose a tint', aliases: ['tone'], run: (e) => Effect.succeed({ text: `Tint: ${e.args}`, isTextDisplayOnly: true }) } } });
            const input = { command: 'tone', args: 'cyan', origin: { kind: 'composer' }, presentation: { isFullscreen: false, columns: 80 } } satisfies Args<'command.run'>;
            const actual = yield* Effect.promise(() => h.invoke('command.run', input, { core: () => ({ text: 'core' }) }));

            expect(actual).toStrictEqual({ text: 'Tint: cyan', isTextDisplayOnly: true });
            expect(Chunk.toReadonlyArray(registrations.current)).toStrictEqual([{ name: 'tint', description: 'Choose a tint', aliases: ['tone'] }]);

            yield* Effect.promise(() => h.end());

            expect(Chunk.toReadonlyArray(disposed.current)).toStrictEqual(['tint']);
        }),
    );

    it.effect('validates declared tool arguments before its handler and disposes its registration', () =>
        Effect.gen(function* () {
            const registered = MutableRef.make(Chunk.empty<unknown>());
            const handled = MutableRef.make(Chunk.empty<number>());
            const disposed = MutableRef.make(Chunk.empty<string>());
            const h = yield* mounted(
                driver(
                    HarnessFixture.host({
                        tool: {
                            register: (spec) => {
                                MutableRef.update(registered, Chunk.append(spec));
                                return Promise.resolve({
                                    tool: 'mcp__sample__double',
                                    dispose: () => {
                                        MutableRef.update(disposed, Chunk.append(spec.name));
                                        return Promise.resolve();
                                    },
                                });
                            },
                        },
                    }),
                ),
            );
            mount(h.on, {
                tools: {
                    double: {
                        description: 'Double a count',
                        input: Schema.Struct({ count: Schema.Int }),
                        run: ({ count }) =>
                            Effect.sync(() => {
                                MutableRef.update(handled, Chunk.append(count));
                                return { result: { doubled: count * 2 } };
                            }),
                    },
                },
            });
            const valid = { tool: 'mcp__sample__double', tool_use_id: 'tool-1', count: 13 } as const;

            expect(yield* Effect.promise(() => h.invoke('tool.run', valid, { core: toolCore }))).toStrictEqual({ result: { doubled: 26 } });

            const invalid = { ...valid, tool_use_id: 'tool-2', count: 'thirteen' };

            const refusal = yield* Schema.decodeUnknownEffect(Schema.Struct({ deny: Schema.String }))(yield* Effect.promise(() => h.invoke('tool.run', invalid, { core: toolCore })));

            expect(refusal.deny).toContain('double');
            expect(yield* Effect.promise(() => h.invoke('tool.run', { ...valid, tool: 'mcp__sample__other' }, { core: toolCore }))).toStrictEqual({ result: { marker: 'unexpected' } });
            expect({ handled: Chunk.toReadonlyArray(handled.current), registered: Chunk.toReadonlyArray(registered.current) }).toMatchObject({
                handled: [13],
                registered: [{ name: 'double', description: 'Double a count', inputSchema: { type: 'object', required: ['count'], properties: { count: { type: 'integer' } } } }],
            });

            yield* Effect.promise(() => h.end());

            expect(Chunk.toReadonlyArray(disposed.current)).toStrictEqual(['double']);
        }),
    );

    it.effect('withholds a private declared agent from other origins and registers then disposes it exactly once', () =>
        Effect.gen(function* () {
            const disposed = MutableRef.make(Chunk.empty<string>());
            const h = yield* mounted(
                driver(
                    HarnessFixture.host({
                        agent: {
                            register: (spec) =>
                                Promise.resolve({
                                    agent: 'sample:colors',
                                    dispose: () => {
                                        MutableRef.update(disposed, Chunk.append(spec.name));
                                        return Promise.resolve();
                                    },
                                }),
                        },
                    }),
                ),
            );
            mount(h.on, { agents: { colors: { description: 'Color reference', prompt: 'Describe a color.', isOffered: false } } });
            const input = { agent: 'sample:colors', description: 'Color reference', source: 'plugin', provider: { plugin: 'sample', tier: 'user' } } as const;

            expect(yield* Effect.promise(() => h.invoke('agent.offer', input, { core: offerCore }))).toStrictEqual({ isOffered: false });
            expect(yield* Effect.promise(() => h.invoke('agent.offer', input, { core: offerCore, plugin: 'sample' }))).toStrictEqual({ isOffered: true });

            yield* Effect.promise(() => h.end());

            expect(Chunk.toReadonlyArray(disposed.current)).toStrictEqual(['colors']);
        }),
    );

    it.effect('returns the synthetic step chunks in order and the corresponding final step', () =>
        Effect.gen(function* () {
            const h = yield* mounted(driver());
            mount(h.on, { hooks: { 'turn.step': (_, next) => next.reply({ answer: 'Cerulean', toolUses: [] }) } });
            const core = Object.assign(
                () => {
                    throw new Error('unexpected upstream call');
                },
                meta('turn.step', 'engine'),
            );
            const stream = h.step({ turnId: 'turn-4', index: 2, model: 'sample', messageCount: 5 }, core);
            const first = yield* Effect.promise(() => stream.next());
            const second = yield* Effect.promise(() => stream.next());
            const final = yield* Effect.promise(() => stream.next());

            expect(first).toStrictEqual({ done: false, value: { kind: 'text', index: 0, text: 'Cerulean' } });
            expect(second).toStrictEqual({ done: false, value: { kind: 'stop', stopReason: 'end_turn', usage: null } });
            expect(final).toStrictEqual({ done: true, value: { turnId: 'turn-4', index: 2, answer: 'Cerulean', toolUses: [], stopReason: 'end_turn', usage: null } });
        }),
    );

    it.effect('bridges upstream async generator chunks and completion without losing the final return', () =>
        Effect.gen(function* () {
            const h = yield* mounted(driver());
            mount(h.on, { hooks: { 'turn.step': (e, next) => next(e).pipe(Channel.map((chunk) => (chunk.kind === 'text' ? { ...chunk, text: chunk.text.toUpperCase() } : chunk))) } });
            const result: TurnStepResult = { turnId: 'turn-7', index: 1, answer: 'blue', toolUses: [], stopReason: 'end_turn', usage: null };
            const core = Object.assign(
                async function* (): AsyncGenerator<TurnStepChunk, TurnStepResult> {
                    yield* Stream.toAsyncIterable(
                        Stream.fromArray<TurnStepChunk>([
                            { kind: 'text', index: 0, text: 'blue' },
                            { kind: 'stop', stopReason: 'end_turn', usage: null },
                        ]),
                    );
                    return result;
                },
                meta('turn.step', 'engine'),
            );
            const stream = h.step({ turnId: 'turn-7', index: 1, model: 'sample', messageCount: 2 }, core);

            expect(yield* Effect.promise(() => stream.next())).toStrictEqual({ done: false, value: { kind: 'text', index: 0, text: 'BLUE' } });
            expect(yield* Effect.promise(() => stream.next())).toStrictEqual({ done: false, value: { kind: 'stop', stopReason: 'end_turn', usage: null } });
            expect(yield* Effect.promise(() => stream.next())).toStrictEqual({ done: true, value: result });
        }),
    );
});
