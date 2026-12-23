import { describe, expect, it } from '@effect/vitest';
import { HarnessError } from '@rasm/claude-harness/errors';
import { mount } from '@rasm/claude-harness/mount';
import { Engine } from '@rasm/claude-harness/session/engine';
import { Ui } from '@rasm/claude-harness/session/ui';
import type { Args, EngineInterface, EventName, EventResult, Frozen, ModelCompleteInput, On, TurnStepChunk, TurnStepResult } from 'claude-code';
import { Array, Channel, Chunk, Context, Effect, Fiber, FiberDiagnostics, Formatter, Layer, Match, MutableRef, Number, Option, Predicate, Record, Result, Schema, Stream } from 'effect';
import { FakeEngine } from '#/fake-engine';

// --- [FIXTURES] ------------------------------------------------------------------------

const meta = <N extends EventName>(event: N, plugin: string) => ({ event, signal: new AbortController().signal, origin: { plugin, tier: 'core' as const }, budget: { ms: 0, remainingMs: Infinity }, trace: [], is: (name: string) => event === name });
const promptInput = (text: string): Args<'prompt.submit'> => ({ text, wait: true, origin: { kind: 'composer' } });
const toolCore = () => ({ result: { marker: 'unexpected' } });

const driver = ($: EngineInterface = FakeEngine.make()) => {
    const hooks = new Map<string, { readonly matcher: unknown; readonly hook: unknown; readonly recover: MutableRef.MutableRef<Option.Option<unknown>> }[]>();
    const invoke = <N extends 'session.end' | 'prompt.submit' | 'model.complete' | 'classic.Stop' | 'command.run' | 'tool.run' | 'agent.offer' | 'turn.complete' | 'theme.set'>(
        event: N,
        input: Frozen<Args<N>>,
        { core, plugin = 'engine' }: { readonly core: (e: Frozen<Args<N>>) => EventResult<N> | Promise<EventResult<N>>; readonly plugin?: string },
    ) => {
        const chain = [...(hooks.get(event) ?? []), ...(hooks.get(`${event.split('.')[0]}.*`) ?? [])].reduceRight<(e: Frozen<Args<N>>) => Promise<unknown>>(
            (onward, entry) => (e) => {
                const matched =
                    Predicate.isReadonlyObject(entry.matcher) &&
                    Predicate.isObjectKeyword(e) &&
                    Record.toEntries(entry.matcher).every(([key, rule]) => {
                        const value: unknown = Reflect.get(e, key);
                        return Match.value(rule).pipe(
                            Match.when(
                                (candidate: unknown): candidate is RegExp => candidate instanceof RegExp,
                                (pattern) => Predicate.isString(value) && pattern.test(value),
                            ),
                            Match.when(globalThis.Array.isArray, (allowed) => allowed.includes(value)),
                            Match.orElse((literal) => value === literal),
                        );
                    });
                const settled = MutableRef.make<Option.Option<Promise<unknown>>>(Option.none());
                const forward = Object.assign(
                    (nextInput: Frozen<Args<N>>) => {
                        const result = onward(nextInput);
                        MutableRef.set(settled, Option.some(result));
                        return result;
                    },
                    meta(event, plugin),
                );
                return matched
                    ? Promise.resolve()
                          .then((): unknown => Reflect.apply(Option.liftPredicate(entry.hook, Predicate.isFunction).pipe(Option.getOrThrowWith(() => new TypeError(`Non-callable hook registered for ${event}`))), undefined, [$, e, forward]))
                          .catch((error: unknown) =>
                              entry.recover.pipe(
                                  MutableRef.get,
                                  Option.filter(Predicate.isFunction),
                                  Option.match({
                                      onNone: () => Promise.reject(Error.isError(error) ? error : new Error(Formatter.format(error))),
                                      onSome: (recover) =>
                                          Promise.resolve(
                                              Reflect.apply(recover, undefined, [
                                                  $,
                                                  e,
                                                  Object.assign(
                                                      (nextInput: Frozen<Args<N>>) =>
                                                          settled.pipe(
                                                              MutableRef.get,
                                                              Option.getOrElse(() => onward(nextInput)),
                                                          ),
                                                      { ...meta(event, plugin), called: settled.pipe(MutableRef.get, Option.isSome), error: { kind: 'throw', message: Error.isError(error) ? error.message : Formatter.format(error) } },
                                                  ),
                                              ]),
                                          ),
                                  }),
                              ),
                          )
                    : onward(e);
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
            const recover = MutableRef.make<Option.Option<unknown>>(Option.none());
            hooks.set(event, [...(hooks.get(event) ?? []), { matcher: hook === undefined ? {} : matcher, hook: hook ?? matcher, recover }]);
            return {
                catch: (handler: unknown) => {
                    MutableRef.set(recover, Option.some(handler));
                },
            };
        }) satisfies On,
        invoke,
        end,
        close: () => (MutableRef.get(closed) ? Promise.resolve(undefined) : end()),
        prompt: (text: string) => invoke('prompt.submit', promptInput(text), { core: (e) => ({ text: e.text }) }),
        step: (input: Args<'turn.step'>, core: (() => AsyncGenerator<TurnStepChunk, TurnStepResult>) & ReturnType<typeof meta<'turn.step'>>) => {
            const hook = Option.liftPredicate(hooks.get('turn.step')?.[0]?.hook, Predicate.isFunction).pipe(Option.getOrThrowWith(() => new TypeError('No turn.step hook registered')));
            const iterator = Option.liftPredicate(Reflect.apply(hook, undefined, [$, input, core]), (value): value is { readonly next: () => unknown } => Predicate.hasProperty(value, 'next') && Predicate.isFunction(value.next)).pipe(Option.getOrThrowWith(() => new TypeError('Hook returned no async iterator')));
            const { next } = iterator;
            return { next: () => Promise.resolve(Reflect.apply(next, iterator, [])) };
        },
    };
};

const mounted = (h: ReturnType<typeof driver>) => Effect.acquireRelease(Effect.succeed(h), () => Effect.promise(() => h.close()));
const traced = () => {
    const events = MutableRef.make<readonly string[]>([]);
    const note = (event: string) =>
        Effect.sync(() => {
            MutableRef.update(events, Array.append(event));
        });
    return { events, layer: Layer.effectDiscard(Effect.acquireRelease(note('open'), () => note('close'))) };
};
const registry = () => {
    const registered = MutableRef.make<readonly unknown[]>([]);
    const disposed = MutableRef.make<readonly string[]>([]);
    const hold = (spec: { readonly name: string }) => {
        MutableRef.update(registered, Array.append(spec));
        return {
            dispose: () => {
                MutableRef.update(disposed, Array.append(spec.name));
                return Promise.resolve();
            },
        };
    };
    const host = FakeEngine.make({
        command: { register: (spec) => Promise.resolve({ ...hold(spec), command: spec.name }) },
        tool: { register: (spec) => Promise.resolve({ ...hold(spec), tool: `mcp__sample__${spec.name}` }) },
        agent: { register: (spec) => Promise.resolve({ ...hold(spec), agent: `sample:${spec.name}` }) },
    });
    return { host, registered, disposed };
};

// --- [TESTS] ---------------------------------------------------------------------------

describe('mounted lifecycle', () => {
    it.effect('starts its layer at the first dispatch, once for dispatches at the same time', () =>
        Effect.gen(function* () {
            const h = yield* mounted(driver());
            const { layer, events } = traced();
            mount(h.on, { layer, hooks: { 'prompt.submit': (e, next) => next({ ...e, text: e.text.toUpperCase() }) } });

            expect(MutableRef.get(events)).toStrictEqual([]);
            expect(yield* Effect.promise(() => Promise.all([h.prompt('red'), h.prompt('blue')]))).toStrictEqual([{ text: 'RED' }, { text: 'BLUE' }]);
            expect(MutableRef.get(events)).toStrictEqual(['open']);
        }),
    );

    it.effect('keeps its layer open as a session clears or resumes, and closes it as the mod unloads', () =>
        Effect.gen(function* () {
            const h = yield* mounted(driver());
            const { layer, events } = traced();
            mount(h.on, { layer, hooks: { 'prompt.submit': (e, next) => next(e) } });
            yield* Effect.promise(() => h.prompt('red'));
            yield* Effect.promise(() => h.end('clear'));
            yield* Effect.promise(() => h.end('resume'));
            yield* Effect.promise(() => h.prompt('green'));

            expect(MutableRef.get(events)).toStrictEqual(['open']);

            yield* Effect.promise(() => h.end('unload'));

            expect(MutableRef.get(events)).toStrictEqual(['open', 'close']);
        }),
    );

    it.effect('rolls back initialization after a failed layer and permits the next dispatch to start again', () =>
        Effect.gen(function* () {
            const h = yield* mounted(driver());
            const starts = MutableRef.make(0);
            const layer = Layer.effectDiscard(HarnessError.of({ _tag: 'Failed', event: 'sample.start' }, 'sample').pipe(Effect.when(Effect.sync(() => MutableRef.updateAndGet(starts, Number.increment) === 1)), Effect.asVoid));
            mount(h.on, { layer, hooks: { 'prompt.submit': (e, next) => next({ ...e, text: 'ready' }) } });
            const failed = yield* Effect.promise(() => h.prompt('first'));

            expect(failed).toStrictEqual({ text: 'first' });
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
                return Promise.resolve({ value: { isAnswered: true as const, text: e.prompt, isSchemaApplied: false, model: 'sample-model', usage: { input_tokens: 3, output_tokens: 7, cache_read_input_tokens: 0, cache_creation_input_tokens: 0 } } });
            };
            const input = { model: 'sample-model', prompt: 'original' };
            yield* Effect.promise(() => h.invoke('model.complete', input, { core: complete, plugin: 'sample' }));
            yield* Effect.promise(() => h.invoke('model.complete', input, { core: complete }));

            expect(Chunk.toReadonlyArray(observed.current)).toStrictEqual(['original']);
            expect(Chunk.toReadonlyArray(requests.current)).toStrictEqual(['original', 'changed']);
        }),
    );

    it.effect.each([
        { fails: 'before next with a fallback', after: false, onError: () => ({ text: 'fallback' }), answer: 'fallback', forwarded: [] },
        { fails: 'before next and is open', after: false, onError: 'open' as const, answer: 'cobalt', forwarded: ['cobalt'] },
        { fails: 'after next with a fallback', after: true, onError: () => ({ text: 'fallback' }), answer: 'cobalt', forwarded: ['cobalt'] },
    ])('answers $answer where a hook fails $fails, and logs the failure', ({ after, onError, answer, forwarded }) =>
        Effect.gen(function* () {
            const logged = MutableRef.make<readonly string[]>([]);
            const submitted = MutableRef.make<readonly string[]>([]);
            const h = yield* mounted(
                driver(
                    FakeEngine.make({
                        ui: {
                            log: (line) => {
                                MutableRef.update(logged, Array.append(line));
                            },
                        },
                    }),
                ),
            );
            const failure = HarnessError.of({ _tag: 'Failed', event: 'sample.hook' }, 'sample');
            mount(h.on, { hooks: { 'prompt.submit': { run: (e, next) => (after ? next(e).pipe(Effect.andThen(failure)) : failure.pipe(Effect.andThen(next(e)))), onError } } });
            const answered = yield* Effect.promise(() =>
                h.invoke('prompt.submit', promptInput('cobalt'), {
                    core: ({ text }) => {
                        MutableRef.update(submitted, Array.append(text));
                        return { text };
                    },
                }),
            );

            expect(answered).toStrictEqual({ text: answer });
            expect(MutableRef.get(submitted)).toStrictEqual(forwarded);
            expect(MutableRef.get(logged).some((line) => line.includes('hook failed'))).toBe(true);
        }),
    );

    it.effect('chains multiple mods in registration order and shares merged layers across them', () =>
        Effect.gen(function* () {
            class Prefix extends Context.Service<Prefix, string>()('@rasm/test-claude-harness/mount.test/Prefix') {}
            const h = yield* mounted(driver());
            mount(h.on, { layer: Layer.succeed(Prefix, 'first'), hooks: { 'prompt.submit': (e, next) => Effect.flatMap(Prefix, (p) => next({ ...e, text: `${p}:${e.text}` })) } }, { hooks: { 'prompt.submit': (e, next) => next({ ...e, text: `${e.text}:second` }) } });

            expect(yield* Effect.promise(() => h.prompt('body'))).toStrictEqual({ text: 'first:body:second' });
        }),
    );

    it.effect('answers agent.run with the completion of its own spawn, come during the spawn or after it', () =>
        Effect.gen(function* () {
            const pendingSpawn = Promise.withResolvers<void>();
            const mode = MutableRef.make<'early' | 'pending'>('early');
            const finishTurn = MutableRef.make<(agentId: string, answer: string) => Promise<unknown>>(() => Promise.resolve(undefined));
            const h = yield* mounted(
                driver(
                    FakeEngine.make({
                        agent: {
                            spawn: () =>
                                MutableRef.get(mode) === 'early'
                                    ? MutableRef.get(finishTurn)('color-worker', 'Blue').then(() => ({ agentId: 'color-worker', model: 'sample-model' }))
                                    : Promise.resolve({ agentId: 'color-worker', model: 'sample-model' }).then((spawned) => {
                                          pendingSpawn.resolve();
                                          return spawned;
                                      }),
                        },
                    }),
                ),
            );
            MutableRef.set(finishTurn, (agentId, answer) => h.invoke('turn.complete', { turnId: 'turn-1', agentId, answer, durationMs: 5, isAborted: false, reason: 'answer' }, { core: (e) => ({ text: e.answer }) }));
            const outcomes = MutableRef.make(Chunk.empty<unknown>());
            mount(h.on, {
                hooks: {
                    'prompt.submit': (e, next) =>
                        Engine.use(({ agent }) => agent.run({ prompt: e.text })).pipe(
                            Effect.tap((outcome) =>
                                Effect.sync(() => {
                                    MutableRef.update(outcomes, Chunk.append(outcome));
                                }),
                            ),
                            Effect.andThen(next(e)),
                        ),
                },
            });
            const diagnostics = yield* FiberDiagnostics.make();
            yield* Effect.withSupervisor(
                Effect.gen(function* () {
                    yield* Effect.promise(() => h.prompt('early color'));
                    MutableRef.set(mode, 'pending');
                    const waiting = yield* Effect.forkChild(Effect.promise(() => h.prompt('pending color')));
                    yield* Effect.promise(() => pendingSpawn.promise);
                    yield* Effect.promise(() => MutableRef.get(finishTurn)('color-worker', 'Green'));
                    yield* Fiber.join(waiting);
                    yield* Effect.promise(() => h.end('unload'));
                }),
                diagnostics,
            );
            yield* FiberDiagnostics.settle(diagnostics);

            expect(Chunk.toReadonlyArray(outcomes.current)).toStrictEqual([
                { agentId: 'color-worker', model: 'sample-model', answer: 'Blue', reason: 'answer' },
                { agentId: 'color-worker', model: 'sample-model', answer: 'Green', reason: 'answer' },
            ]);
            expect(yield* FiberDiagnostics.snapshot(diagnostics)).toStrictEqual([]);
        }),
    );

    it.effect('refuses a theme preview over a backdrop it saw another plugin set', () =>
        Effect.gen(function* () {
            const h = yield* mounted(driver());
            const refusal = MutableRef.make<Option.Option<HarnessError>>(Option.none());
            mount(h.on, {
                hooks: {
                    'prompt.submit': (e, next) =>
                        Ui.use(({ theme }) => theme.preview({ backdrop: { scene: 'ours' } }).pipe(Effect.scoped, Effect.result)).pipe(
                            Effect.tap((outcome) =>
                                Effect.sync(() => {
                                    MutableRef.set(refusal, Result.getFailure(outcome));
                                }),
                            ),
                            Effect.andThen(next(e)),
                        ),
                },
            });
            yield* Effect.promise(() => h.invoke('theme.set', { backdrop: { scene: 'theirs' } }, { core: () => ({ value: { isDrawn: true, requestId: 't1' } }), plugin: 'other' }));
            yield* Effect.promise(() => h.prompt('preview'));

            expect(refusal.pipe(MutableRef.get, Option.getOrUndefined)?.reason).toStrictEqual({ _tag: 'Conflict', owner: 'other' });
        }),
    );

    it.effect('blocks a stop for the same reason once, never while a block already runs, and again after a clear', () =>
        Effect.gen(function* () {
            const h = yield* mounted(driver());
            mount(h.on, { hooks: { 'classic.Stop': () => Effect.succeed({ block: 'review pending' }) } });
            const input = { hook_event_name: 'Stop', session_id: 's', transcript_path: '/sample/transcript.jsonl', cwd: '/sample', stop_hook_active: false } as const;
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
    it.effect('runs a declared command called by its alias', () =>
        Effect.gen(function* () {
            const { host, registered } = registry();
            const h = yield* mounted(driver(host));
            mount(h.on, { commands: { tint: { description: 'Choose a tint', aliases: ['tone'], run: (e) => Effect.succeed({ text: `Tint: ${e.args}`, isTextDisplayOnly: true }) } } });
            const input = { command: 'tone', args: 'cyan', origin: { kind: 'composer' }, presentation: { isFullscreen: false, columns: 80 } } satisfies Args<'command.run'>;

            expect(yield* Effect.promise(() => h.invoke('command.run', input, { core: () => ({ text: 'core' }) }))).toStrictEqual({ text: 'Tint: cyan', isTextDisplayOnly: true });
            expect(MutableRef.get(registered)).toStrictEqual([{ name: 'tint', description: 'Choose a tint', aliases: ['tone'] }]);
        }),
    );

    it.effect('disposes each command, tool, and agent it registered once as the mod unloads', () =>
        Effect.gen(function* () {
            const { host, disposed } = registry();
            const h = yield* mounted(driver(host));
            mount(h.on, {
                hooks: { 'prompt.submit': (e, next) => next(e) },
                commands: { tint: { description: 'Choose a tint', run: () => Effect.succeed({ text: 'tint' }) } },
                tools: { double: { description: 'Double a count', input: Schema.Struct({}), run: () => Effect.succeed({ result: {} }) } },
                agents: { colors: { description: 'Color reference', prompt: 'Describe a color.', isOffered: true } },
            });
            yield* Effect.promise(() => h.prompt('red'));

            expect(MutableRef.get(disposed)).toStrictEqual([]);

            yield* Effect.promise(() => h.end());

            expect(MutableRef.get(disposed).toSorted()).toStrictEqual(['colors', 'double', 'tint']);
        }),
    );

    it.effect('hands a declared tool its decoded arguments, and denies arguments outside its schema', () =>
        Effect.gen(function* () {
            const { host, registered } = registry();
            const handled = MutableRef.make<readonly number[]>([]);
            const h = yield* mounted(driver(host));
            mount(h.on, {
                tools: {
                    double: {
                        description: 'Double a count',
                        input: Schema.Struct({ count: Schema.Int }),
                        run: ({ count }) =>
                            Effect.sync(() => {
                                MutableRef.update(handled, Array.append(count));
                                return { result: { doubled: count * 2 } };
                            }),
                    },
                },
            });
            const call = (count: unknown) => Effect.promise(() => h.invoke('tool.run', { tool: 'mcp__sample__double', tool_use_id: 'tool-1', count }, { core: toolCore }));

            const accepted = yield* call(13);
            const refused = yield* call('thirteen');

            expect(accepted).toStrictEqual({ result: { doubled: 26 } });
            expect((yield* Schema.decodeUnknownEffect(Schema.Struct({ deny: Schema.String }))(refused)).deny).toMatch(/^double: /v);
            expect(MutableRef.get(handled)).toStrictEqual([13]);
            expect(MutableRef.get(registered)).toMatchObject([{ name: 'double', description: 'Double a count', inputSchema: { type: 'object', required: ['count'], properties: { count: { type: 'integer' } } } }]);
        }),
    );

    it.effect('leaves a tool another server declares to the host', () =>
        Effect.gen(function* () {
            const { host } = registry();
            const h = yield* mounted(driver(host));
            mount(h.on, { tools: { double: { description: 'Double a count', input: Schema.Struct({}), run: () => Effect.die(new Error('unexpected call')) } } });

            expect(yield* Effect.promise(() => h.invoke('tool.run', { tool: 'mcp__other__double', tool_use_id: 'tool-1' }, { core: toolCore }))).toStrictEqual(toolCore());
        }),
    );

    it.effect.each([
        { plugin: 'engine', isOffered: false },
        { plugin: 'sample', isOffered: true },
    ])('offers an agent declared private to its own plugin alone: $plugin', ({ plugin, isOffered }) =>
        Effect.gen(function* () {
            const { host } = registry();
            const h = yield* mounted(driver(host));
            mount(h.on, { agents: { colors: { description: 'Color reference', prompt: 'Describe a color.', isOffered: false } } });
            const input = { agent: 'sample:colors', description: 'Color reference', source: 'plugin', provider: { plugin: 'sample', tier: 'user' } } as const;

            expect(yield* Effect.promise(() => h.invoke('agent.offer', input, { core: () => ({ isOffered: true }), plugin }))).toStrictEqual({ isOffered });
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
