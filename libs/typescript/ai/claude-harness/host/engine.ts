import type { AgentCallArgs, AgentInfo, AgentSpawnArgs, CommandSpec, ConfigSetArgs, EngineInterface, FsBytes, FsStatOptions, InvalidatableEventName, NotifyOptions, ProcessRunInit, SessionMessage, SessionUsageArgs, SettingsSource, ToastOptions, ToolSpec, TurnCompleteReason } from 'claude-code';
import { Array, Boolean, ByteSize, Cause, Config, ConfigProvider, type Data, Deferred, Effect, Equivalence, Exit, FiberSet, Function, HashSet, Match, MutableRef, Number, Option, Predicate, Record, Ref, Result, Semaphore, Struct, SubscriptionRef, UndefinedOr } from 'effect';
import { HarnessError } from '#/errors';
import { HostCall } from '#/host/call';

// --- [TYPES] ---------------------------------------------------------------------------

type AgentOutcome = { readonly answer: string; readonly reason: TurnCompleteReason };
type AgentSpec = Parameters<EngineInterface['agent']['register']>[0];

// --- [CONSTANTS] -----------------------------------------------------------------------

const SAME_ROWS = Record.makeEquivalence(Equivalence.strictEqual<string>());
const ENV_FLAG = Config.Boolean();

// --- [OPERATIONS] ----------------------------------------------------------------------

const registerAll = <A, R extends { readonly dispose: () => Promise<void> }>(event: 'tool.register' | 'agent.register' | 'command.register', declarations: Record.ReadonlyRecord<string, A>, register: (name: string, declaration: A) => Promise<R>) =>
    Effect.filterMapEffect(
        Record.toEntries(declarations),
        ([key, declaration]) =>
            Effect.acquireRelease(
                HostCall.engine(event, key, () => register(key, declaration)),
                ({ dispose }) => HostCall.engine(event, key, () => dispose()).pipe(Effect.catchCause((cause) => Effect.logWarning('registration dispose failed', cause).pipe(Effect.annotateLogs({ event, name: key })))),
            ).pipe(
                Effect.map((registered) => Result.succeed([key, registered] as const)),
                Effect.catchCause((cause) => Effect.as(Effect.logWarning('registration failed', cause).pipe(Effect.annotateLogs({ event, name: key })), Result.failVoid)),
            ),
        { concurrency: 'unbounded' },
    ).pipe(Effect.map(Record.fromEntries));

const readMessages = <A>(subject: string, run: () => Promise<readonly A[] | { readonly deny: string }>): Effect.Effect<readonly A[], HarnessError> =>
    HostCall.engine('session.messages', subject, { run, refusal: (answer) => ('deny' in answer ? answer.deny : undefined) }).pipe(Effect.filterOrElse((answer): answer is readonly A[] => !('deny' in answer), Effect.die));

// --- [COMPOSITION] ---------------------------------------------------------------------

function makeEngine(
    $: EngineInterface,
    {
        turns,
        band,
        tools,
        agents,
        commands,
        background,
        agentCompletions,
    }: {
        readonly turns: SubscriptionRef.SubscriptionRef<HashSet.HashSet<Option.Option<string>>>;
        readonly band: Option.Option<Ref.Ref<Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, string>>>>;
        readonly tools: Record.ReadonlyRecord<string, Omit<ToolSpec, 'name'>>;
        readonly agents: Record.ReadonlyRecord<string, Omit<AgentSpec, 'name'> & { readonly isOffered: boolean }>;
        readonly commands: Record.ReadonlyRecord<string, Omit<CommandSpec, 'name'>>;
        readonly background: FiberSet.FiberSet<unknown, never>;
        readonly agentCompletions: { readonly waiters: Map<string, Deferred.Deferred<AgentOutcome>>; readonly early: Map<string, AgentOutcome>; readonly inFlightSpawns: MutableRef.MutableRef<number> };
    },
) {
    const surfaces = HostCall.engine('session.surfaces', 'session', () => $.session.surfaces());
    const limits = HostCall.engine('agent.limits', 'session', () => $.agent.limits());
    const print = (text: string) =>
        surfaces.pipe(
            Effect.map((active) => (Array.isReadonlyArrayNonEmpty(active) ? 'transcript' : 'debug')),
            Effect.orElseSucceed(() => 'debug' as const),
            Effect.flatMap((to) => Effect.sync(() => $.ui.log(text, { to }))),
        );
    const appendUserMessage = (text: string, agent: Option.Option<string>) =>
        Effect.asVoid(
            HostCall.engine('session.append', Option.getOrElse(agent, Function.constant('main')), { run: () => $.session.append({ message: { type: 'user', content: [{ type: 'text', text }] }, ...Option.match(agent, { onNone: () => ({}), onSome: (agentId) => ({ agentId }) }) }), refusal: Struct.get('deny') }),
        );
    const readSetting = (key: string) => HostCall.engine('settings.read', key, () => $.settings.read({ key })).pipe(Effect.map(Option.fromUndefinedOr));
    const readFlag = (value: string | undefined) => Effect.option(ENV_FLAG.parse(ConfigProvider.fromUnknown(value)));
    const isRunning = (agent: Option.Option<string>) => turns.pipe(SubscriptionRef.get, Effect.map(HashSet.has(agent)));
    const spawnAgent = (args: AgentSpawnArgs) => {
        const subject = args.subagentType ?? args.name ?? 'agent';
        return HostCall.engine('agent.spawn', subject, { run: () => $.agent.spawn(args), refusal: Struct.get('deny') }).pipe(
            Effect.flatMap((answer) => (answer.deny === undefined ? Effect.succeed({ model: answer.model, agentId: Option.fromUndefinedOr(answer.agentId), teammateId: Option.fromUndefinedOr(answer.teammateId) }) : Effect.die(answer))),
        );
    };
    return Effect.gen(function* () {
        const [bandPermits, notifyPermits] = yield* Effect.all([Semaphore.make(1), Semaphore.make(1)]);
        const notify = (key: string, text: Option.Option<string>, options?: Omit<NotifyOptions, 'key'>) =>
            Option.match(text, {
                onNone: () => Effect.asVoid(HostCall.engine('ui.cancelNotify', key, () => $.ui.cancelNotify(key))),
                onSome: (body) =>
                    HostCall.engine('ui.notify', key, () => $.ui.notify(body, { ...options, key })).pipe(
                        Effect.filterOrElse(
                            (sent) => sent.isSent,
                            ({ reason }) => Effect.log('notification skipped').pipe(Effect.annotateLogs({ key, reason })),
                        ),
                        Effect.asVoid,
                    ),
            }).pipe(Semaphore.withPermit(notifyPermits));
        yield* band.pipe(
            Option.map((rows) =>
                Effect.addFinalizer(() =>
                    Ref.getAndSet(rows, {}).pipe(
                        Effect.map((shown) => Array.dedupe(Record.values(shown).flatMap(Record.keys))),
                        Effect.filterOrElse(Array.isReadonlyArrayEmpty, (keys) => Effect.sync(() => $.ui.invalidate('ui.render')).pipe(Effect.andThen(Effect.forEach(keys, (key) => Effect.exit(notify(key, Option.none())))), Effect.flatMap(Exit.asVoidAll))),
                        Effect.uninterruptible,
                        Semaphore.withPermit(bandPermits),
                        Effect.catchCause((cause) => Effect.logWarning('band clear failed', cause)),
                    ),
                ),
            ),
            Effect.transposeOption,
        );
        const [registeredTools, registeredCommands] = yield* Effect.all(
            [registerAll('tool.register', tools, (name, spec) => $.tool.register({ ...spec, name })).pipe(Effect.map(Record.map(Struct.get('tool')))), registerAll('command.register', commands, (name, spec) => $.command.register({ ...spec, name })).pipe(Effect.map(Record.map(Struct.get('command'))))],
            { concurrency: 'unbounded' },
        );
        const registeredAgents = yield* registerAll('agent.register', agents, (name, declaration) => $.agent.register({ ...Struct.omit(declaration, ['isOffered']), name })).pipe(Effect.map(Record.map(Struct.get('agent'))));
        return {
            deliver: (
                delivery: Data.TaggedEnum<{
                    Toast: { readonly text: Option.Option<string>; readonly options?: ToastOptions };
                    Notification: { readonly key: string; readonly text: Option.Option<string>; readonly options?: Omit<NotifyOptions, 'key'> };
                    Band: { readonly group: string; readonly rows: Record.ReadonlyRecord<string, string> };
                    Transcript: { readonly text: string };
                    Message: { readonly text: string; readonly agent: Option.Option<string> };
                    Note: { readonly text: string; readonly agent: Option.Option<string> };
                }>,
            ) =>
                Match.valueTags(delivery, {
                    Toast: ({ text, options }) => Effect.sync(() => $.ui.toast(Option.getOrUndefined(text), options)),
                    Notification: ({ key, text, options }) => notify(key, text, options),
                    Band: Effect.fnUntraced(
                        function* ({ group, rows }) {
                            const held = yield* Effect.fromOption(band, () => HarnessError.of({ _tag: 'Unconfigured' }, `band group ${group}`));
                            const previous = yield* Ref.modify(held, (shown) => [shown[group] ?? {}, Record.isEmptyReadonlyRecord(rows) ? Record.remove(shown, group) : Record.set(shown, group, rows)]).pipe(
                                Effect.filterOrElse(
                                    (shown) => SAME_ROWS(rows, shown),
                                    (changed) => Effect.sync(() => $.ui.invalidate('ui.render')).pipe(Effect.as(changed)),
                                ),
                            );
                            yield* Exit.asVoidAll(yield* Effect.forEach(Record.keys(Record.difference(rows, previous)), (key) => Effect.exit(notify(key, Record.get(rows, key)))));
                        },
                        Effect.uninterruptible,
                        Semaphore.withPermit(bandPermits),
                    ),
                    Transcript: ({ text }) => print(text),
                    Note: ({ text, agent }) => appendUserMessage(text, agent),
                    Message: ({ text, agent }) =>
                        isRunning(agent).pipe(
                            Effect.flatMap((running) =>
                                running
                                    ? appendUserMessage(text, agent)
                                    : Option.match(agent, {
                                          onSome: (agentId) => Effect.asVoid(HostCall.engine('session.send', agentId, { run: () => $.session.send({ to: { agentId }, text }), refusal: Struct.get('reason') })),
                                          onNone: () => Effect.asVoid(HostCall.engine('prompt.submit', 'main', { run: () => $.prompt.submit({ text }), refusal: Struct.get('drop') })),
                                      }),
                            ),
                        ),
                }),
            invalidate: (event: InvalidatableEventName, loop?: Parameters<EngineInterface['ui']['invalidate']>[1]) => Effect.sync(() => $.ui.invalidate(event, loop)),
            compile: (bytes: Uint8Array) => HostCall.engine('wasm.compile', ByteSize.format(ByteSize.bytes(bytes.byteLength)), () => $.wasm.compile(bytes)),
            callTool: (args: AgentCallArgs) => HostCall.engine('agent.call', args.tool, (signal) => $.agent.call(args, { signal })),
            id: HostCall.engine('session.id', 'session', () => $.session.id()),
            cwd: HostCall.engine('session.cwd', 'session', () => $.session.cwd()),
            root: HostCall.engine('session.root', 'session', () => $.session.root()),
            model: HostCall.engine('session.model', 'session', () => $.session.model()),
            turnCount: HostCall.engine('session.turns', 'session', () => $.session.turns()),
            repo: HostCall.engine('session.repo', 'session', () => $.session.repo()).pipe(Effect.map(Option.fromNullOr)),
            info: HostCall.engine('session.info', 'session', () => $.session.info()),
            surfaces,
            isInteractive: Effect.map(surfaces, Array.isReadonlyArrayNonEmpty),
            usage: HostCall.engine('session.usage', 'session', () => $.session.usage()),
            usageBreakdown: (args: SessionUsageArgs) => HostCall.engine('session.usage', 'breakdown', () => $.session.usage(args)),
            version: HostCall.engine('session.version', 'session', () => $.session.version()),
            now: HostCall.engine('clock.now', 'clock', () => $.clock.now()),
            settings: { all: HostCall.engine('settings.read', 'all', () => $.settings.read()), source: (source: SettingsSource) => HostCall.engine('settings.read', source, () => $.settings.read({ source })), key: readSetting },
            autoMemory: Effect.all(
                [
                    HostCall.engine('env.get', 'CLAUDE_CODE_DISABLE_AUTO_MEMORY', () => $.env.get('CLAUDE_CODE_DISABLE_AUTO_MEMORY')).pipe(Effect.flatMap(readFlag)),
                    HostCall.engine('env.get', 'CLAUDE_CODE_SAFE_MODE', () => $.env.get('CLAUDE_CODE_SAFE_MODE')).pipe(Effect.flatMap(readFlag)),
                    readSetting('autoMemoryEnabled'),
                    readSetting('autoMemoryDirectory'),
                ],
                { concurrency: 'unbounded' },
            ).pipe(
                Effect.map(([disabled, safeMode, enabled, directory]) => ({
                    isEnabled:
                        !Option.contains(safeMode, true) &&
                        disabled.pipe(
                            Option.map(Boolean.not),
                            Option.getOrElse(() => !Option.contains(enabled, false)),
                        ),
                    directory: Option.filter(directory, Predicate.isString),
                })),
            ),
            config: { list: HostCall.engine('config.list', 'config', () => $.config.list()), set: (args: ConfigSetArgs) => HostCall.engine('config.set', args.key, { run: () => $.config.set(args), refusal: Struct.get('deny') }) },
            files: {
                stat: (path: string, options?: FsStatOptions) => HostCall.platform('fs.stat', path, () => $.fs.stat(path, options)),
                list: (path: string) => HostCall.platform('fs.list', path, () => $.fs.list(path)),
                writeIf: (path: string, data: string | FsBytes, ifVersion: number) => HostCall.platform('fs.write', path, () => $.fs.write(path, data, { ifVersion })),
                removeIf: (path: string, ifVersion: number) => HostCall.platform('fs.remove', path, () => $.fs.remove(path, { ifVersion })),
            },
            process: { run: (argv: readonly [program: string, ...args: readonly string[]], init?: ProcessRunInit) => HostCall.platform('process.run', argv[0], () => $.process.run(argv, init)) },
            agent: {
                spawn: spawnAgent,
                register: (spec: AgentSpec) =>
                    Effect.acquireRelease(
                        HostCall.engine('agent.register', spec.name, () => $.agent.register(spec)),
                        ({ dispose }) => HostCall.engine('agent.register', spec.name, () => dispose()).pipe(Effect.catchCause((cause) => Effect.logWarning('agent dispose failed', cause).pipe(Effect.annotateLogs({ event: 'agent.register', name: spec.name })))),
                    ).pipe(Effect.map(Struct.get('agent'))),
                run: Effect.fnUntraced(function* (args: AgentSpawnArgs) {
                    const { waiters, early, inFlightSpawns } = agentCompletions;
                    const subject = args.subagentType ?? args.name ?? 'agent';
                    const registration = yield* Effect.scoped(
                        Effect.gen(function* () {
                            yield* Effect.acquireRelease(
                                Effect.sync(() => {
                                    MutableRef.update(inFlightSpawns, Number.increment);
                                }),
                                () =>
                                    Effect.sync(() => MutableRef.updateAndGet(inFlightSpawns, (count) => Math.max(0, count - 1))).pipe(
                                        Effect.flatMap((remaining) =>
                                            remaining === 0
                                                ? Effect.sync(() => {
                                                      early.clear();
                                                  })
                                                : Effect.void,
                                        ),
                                        Effect.asVoid,
                                    ),
                            );
                            const spawned = yield* spawnAgent(args);
                            const agentId = yield* Effect.fromOption(spawned.agentId, () => HarnessError.of({ _tag: 'InvalidReply', detail: 'agent spawn returned no agentId' }, subject, spawned));
                            return yield* UndefinedOr.match(early.get(agentId), {
                                onDefined: (outcome) =>
                                    Effect.sync(() => {
                                        early.delete(agentId);
                                    }).pipe(Effect.as({ _tag: 'Ready' as const, agentId, model: spawned.model, outcome })),
                                onUndefined: () =>
                                    Deferred.make<AgentOutcome>().pipe(
                                        Effect.tap((deferred) =>
                                            Effect.sync(() => {
                                                waiters.set(agentId, deferred);
                                            }),
                                        ),
                                        Effect.map((deferred) => ({ _tag: 'Pending' as const, agentId, model: spawned.model, deferred })),
                                    ),
                            });
                        }),
                    );
                    return yield* Match.valueTags(registration, {
                        Ready: ({ agentId, model, outcome }) => Effect.succeed({ agentId, model, ...outcome }),
                        Pending: ({ agentId, model, deferred }) =>
                            Deferred.await(deferred).pipe(
                                Effect.map((outcome) => ({ agentId, model, ...outcome })),
                                Effect.ensuring(
                                    Effect.sync(() => {
                                        waiters.delete(agentId);
                                    }),
                                ),
                            ),
                    });
                }),
                limits,
            },
            agents: Effect.map(
                HostCall.engine('agent.list', 'session', () => $.agent.list()),
                (listed): Record.ReadonlyRecord<string, AgentInfo> => Record.fromIterableBy(listed, Struct.get('id')),
            ),
            limits,
            messages: (query?: { readonly agent?: string | undefined; readonly range?: { readonly _tag: 'Last'; readonly count: number } | { readonly _tag: 'After'; readonly uuid: string } | undefined } | { readonly id: string }): Effect.Effect<readonly SessionMessage[], HarnessError> => {
                const subject = Match.value(query).pipe(
                    Match.when(Match.undefined, () => 'main'),
                    Match.when({ id: Match.string }, ({ id }) => id),
                    Match.orElse(({ agent }) => agent ?? 'main'),
                );
                return readMessages(subject, () =>
                    Match.value(query).pipe(
                        Match.when(Match.undefined, () => $.session.messages()),
                        Match.when({ id: Match.string }, ({ id }) => $.session.messages({ id })),
                        Match.orElse(({ agent, range }) => $.session.messages({ ...(agent !== undefined && { agentId: agent }), ...(range !== undefined && Match.valueTags(range, { Last: ({ count }) => ({ last: count }), After: ({ uuid }) => ({ after: uuid }) })) })),
                    ),
                );
            },
            apiMessages: (query?: { readonly agent?: string | undefined; readonly last?: number | undefined }) => readMessages(query?.agent ?? 'main', () => $.session.messages({ as: 'api', ...(query?.agent !== undefined && { agentId: query.agent }), ...(query?.last !== undefined && { last: query.last }) })),
            detach: <A, E, R>(label: string, effect: Effect.Effect<A, E, R>) =>
                Effect.context<R>().pipe(
                    Effect.flatMap((context) =>
                        FiberSet.run(background)(
                            effect.pipe(
                                Effect.provideContext(context),
                                Effect.catchCause((cause) => Effect.logWarning(`${label} failed`, cause).pipe(Effect.andThen(Cause.hasInterruptsOnly(cause) ? Effect.void : print(`${label} failed: ${Cause.prettyErrors(cause).map(Struct.get('message')).join('; ')}`)))),
                                Effect.asVoid,
                            ),
                        ),
                    ),
                    Effect.tap((fiber) =>
                        Effect.sync(() => {
                            const done = Promise.withResolvers<void>();
                            fiber.addObserver(() => {
                                done.resolve();
                            });
                            $.session.waitUntil(done.promise, { label });
                        }),
                    ),
                    Effect.asVoid,
                ),
            isRunning,
            turns: SubscriptionRef.changes(turns),
            plugin: { name: $.plugin.name, root: $.plugin.root, tools: registeredTools, agents: registeredAgents, commands: registeredCommands },
        };
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeEngine };
