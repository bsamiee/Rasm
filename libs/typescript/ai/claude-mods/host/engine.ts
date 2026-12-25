import type { AgentCallArgs, AgentInfo, AgentSpawnArgs, Args, CommandSpec, EngineInterface, EventName, FsAncestorsRequest, FsBytes, FsStatOptions, Frozen, ModelCompleteRequest, ModelForkRequest, ProcessRunInit, SessionUsageArgs, SettingsSource, ToolSpec } from 'claude-code';
import { Array, Boolean, ByteSize, Cause, Channel, Config, ConfigProvider, Effect, FiberSet, Formatter, flow, HashSet, Option, Predicate, PubSub, Record, Ref, Schema, Struct, SubscriptionRef } from 'effect';
import { ModError } from '#/errors';
import { call } from '#/host/call';
import { systemCall } from '#/host/system-call';

// --- [TYPES] ---------------------------------------------------------------------------

type AgentSpec = Parameters<EngineInterface['agent']['register']>[0];
type Calls<N extends keyof EngineInterface, K extends keyof EngineInterface[N] = keyof EngineInterface[N]> = { readonly [P in K]: EngineInterface[N][P] extends (...args: infer A) => Promise<infer V> ? (...args: A) => Effect.Effect<Exclude<V, { readonly deny: string }>, ModError> : never };

type ModelRequest = Parameters<EngineInterface['model']['complete']>[0] | (Omit<ModelCompleteRequest, 'model'> & { readonly model?: string; readonly from: object });

const Launched = Schema.Struct({ agentId: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeLaunched = Schema.decodeUnknownEffect(Launched);
const flag = Config.Boolean();
const readFlag = (value: string | undefined) => Effect.option(flag.parse(ConfigProvider.fromUnknown(value)));

const registerAll = <A extends { readonly name: string }, R, B>(
    event: 'tool.register' | 'command.register' | 'agent.register',
    specs: Record.ReadonlyRecord<string, Omit<A, 'name'>>,
    register: (name: string, spec: Omit<A, 'name'>) => Promise<R>,
    read: (registered: Exclude<R, { readonly deny: string }>) => B,
): Effect.Effect<Record.ReadonlyRecord<string, B>> =>
    Effect.forEach(
        Record.toEntries(specs),
        ([name, spec]) =>
            call(event, name, () => register(name, spec)).pipe(
                Effect.map((registered) => [name, read(registered)] as const),
                Effect.tapError((error) => Effect.logWarning('registration failed', Cause.fail(error))),
                Effect.option,
                Effect.annotateLogs({ event, name }),
            ),
        { concurrency: 'unbounded' },
    ).pipe(Effect.map(flow(Array.getSomes, Record.fromEntries)));

const lift =
    <A extends readonly unknown[], V>(event: EventName, run: (...args: A) => PromiseLike<V>) =>
    (...args: A) =>
        call(event, Predicate.isString(args[0]) ? args[0] : event, () => run(...args));

function makeEngine(
    $: EngineInterface,
    { tools, commands, agents, log }: { readonly tools: Record.ReadonlyRecord<string, Omit<ToolSpec, 'name'>>; readonly commands: Record.ReadonlyRecord<string, Omit<CommandSpec, 'name'>>; readonly agents: Record.ReadonlyRecord<string, Omit<AgentSpec, 'name'>>; readonly log: (text: string) => Effect.Effect<void> },
) {
    const facts = {
        id: call('session.id', 'session', () => $.session.id()),
        cwd: call('session.cwd', 'session', () => $.session.cwd()),
        root: call('session.root', 'session', () => $.session.root()),
        model: call('session.model', 'session', () => $.session.model()),
        turns: call('session.turns', 'session', () => $.session.turns()),
        repo: Effect.map(
            call('session.repo', 'session', () => $.session.repo()),
            Option.fromNullOr,
        ),
        info: call('session.info', 'session', () => $.session.info()),
        version: call('session.version', 'session', () => $.session.version()),
        surfaces: call('session.surfaces', 'session', () => $.session.surfaces()),
        usage: (args?: SessionUsageArgs) => call('session.usage', 'session', () => $.session.usage(args)),
        messages: ({ agentId = 'main', ...range }: { readonly agentId?: string | undefined; readonly last?: number; readonly after?: string } = {}) => call('session.messages', agentId, () => $.session.messages({ ...range, ...(agentId !== 'main' && { agentId }) })),
        savedMessages: (id: string) => call('session.messages', id, () => $.session.messages({ id })),
        apiMessages: ({ agentId = 'main', ...range }: { readonly agentId?: string | undefined; readonly last?: number } = {}) => call('session.messages', agentId, () => $.session.messages({ as: 'api', ...range, ...(agentId !== 'main' && { agentId }) })),
    };
    const setting = (key: string) =>
        Effect.map(
            call('settings.read', key, () => $.settings.read({ key })),
            Option.fromUndefinedOr,
        );
    const callTool = (args: AgentCallArgs) => call('agent.call', args.tool, (signal) => $.agent.call(args, { signal }));
    return Effect.gen(function* () {
        const [background, completions, running, blocked] = yield* Effect.all([FiberSet.make<void, never>(), PubSub.unbounded<Frozen<Args<'turn.complete'>>>(), SubscriptionRef.make(HashSet.empty<string | undefined>()), Ref.make(HashSet.empty<readonly [session: string, agent: string | undefined, reason: string]>())]);
        const [registeredTools, registeredCommands] = yield* Effect.all(
            [
                registerAll<ToolSpec, Awaited<ReturnType<typeof $.tool.register>>, string>('tool.register', tools, (name, spec) => $.tool.register({ ...spec, name }), Struct.get('tool')),
                registerAll<CommandSpec, Awaited<ReturnType<typeof $.command.register>>, string>('command.register', commands, (name, spec) => $.command.register({ ...spec, name }), Struct.get('command')),
            ],
            { concurrency: 'unbounded' },
        );
        const registeredAgents = yield* registerAll<AgentSpec, Awaited<ReturnType<typeof $.agent.register>>, string>('agent.register', agents, (name, spec) => $.agent.register({ ...spec, name, ...(spec.tools !== undefined && { tools: spec.tools.map((tool) => registeredTools[tool] ?? tool) }) }), Struct.get('agent'));
        const spawn = (args: AgentSpawnArgs) => {
            const { subagentType, name = 'agent' } = args;
            const spawned = call('agent.spawn', subagentType ?? name, () => $.agent.spawn({ ...args, ...(subagentType !== undefined && { subagentType: registeredAgents[subagentType] ?? subagentType }) }));
            return Effect.flatMap(spawned, ({ agentId, model }) => (agentId === undefined ? ModError.of({ _tag: 'InvalidReply', detail: 'no agent id' }, subagentType ?? name) : Effect.succeed({ agentId, model })));
        };
        return {
            completions,
            running,
            service: {
                plugin: { name: $.plugin.name, root: $.plugin.root, tools: registeredTools, commands: registeredCommands, agents: registeredAgents },
                session: {
                    ...facts,
                    ...({
                        authorize: lift('session.authorize', () => $.session.authorize()),
                        compact: lift('session.compact', (args) => $.session.compact(args)),
                        identity: lift('session.identity', () => $.session.identity()),
                        load: lift('session.load', (args) => $.session.load(args)),
                        machine: lift('session.machine', () => $.session.machine()),
                        redact: lift('session.redact', (text) => $.session.redact(text)),
                    } satisfies Calls<'session', 'authorize' | 'compact' | 'identity' | 'load' | 'machine' | 'redact'>),
                    append: (text: string, agentId?: string) => Effect.asVoid(call('session.append', agentId ?? 'main', () => $.session.append({ message: { type: 'user', content: [{ type: 'text', text }] }, ...(agentId !== undefined && { agentId }) }))),
                    send: (text: string, agentId?: string) =>
                        agentId === undefined
                            ? call('prompt.submit', 'main', () => $.prompt.submit({ text, wait: false }).then(({ drop }) => (drop === undefined ? {} : { deny: drop }))).pipe(Effect.asVoid)
                            : call('session.send', agentId, () => $.session.send({ to: { agentId }, text }).then(({ reason }) => (reason === undefined ? {} : { deny: reason }))).pipe(Effect.asVoid),
                    claimStop: ({ session_id, agent_id, stop_hook_active }: Pick<Frozen<Args<'classic.SubagentStop'>>, 'session_id' | 'stop_hook_active'> & { readonly agent_id?: string }, reason: string) =>
                        Ref.modify(blocked, (held) => [!stop_hook_active && !HashSet.has(held, [session_id, agent_id, reason]), stop_hook_active ? held : HashSet.add(held, [session_id, agent_id, reason])]),
                    waitUntil: <A, E, R>(label: string, effect: Effect.Effect<A, E, R>) =>
                        Effect.map(FiberSet.runtimePromise(background)<R>(), (run) => {
                            const reported = Effect.catchCause(effect, (cause) => Effect.andThen(Effect.logWarning(`${label} failed`, cause), Cause.hasInterruptsOnly(cause) ? Effect.void : log(`${label} failed: ${Cause.prettyErrors(cause).map(Struct.get('message')).join('; ')}`)));
                            $.session.waitUntil(run(Effect.asVoid(reported)), { label });
                        }),
                },
                agent: {
                    list: Effect.map(
                        call('agent.list', 'session', () => $.agent.list()),
                        (listed): Record.ReadonlyRecord<string, AgentInfo> => Record.fromIterableBy(listed, Struct.get('id')),
                    ),
                    limits: call('agent.limits', 'session', () => $.agent.limits()),
                    call: callTool,
                    register: (spec: AgentSpec) =>
                        Effect.acquireRelease(
                            call('agent.register', spec.name, () => $.agent.register(spec)),
                            ({ dispose }) => Effect.ignore(call('agent.register', spec.name, dispose), { log: 'Warn', message: 'agent not disposed' }),
                        ).pipe(Effect.map(Struct.get('agent'))),
                    launch: ({ agentId, ...input }: { readonly subagent_type: string; readonly description: string; readonly prompt: string; readonly agentId?: string | undefined }) =>
                        Effect.flatMap(callTool({ tool: 'Agent', input: { ...input, subagent_type: registeredAgents[input.subagent_type] ?? input.subagent_type }, ...(agentId !== undefined && { agentId }) }), ({ result, text }) =>
                            Effect.mapBoth(decodeLaunched(result), { onSuccess: Struct.get('agentId'), onFailure: ModError.from({ _tag: 'InvalidReply', detail: text ?? Formatter.format(result) }, input.subagent_type) }),
                        ),
                    spawn,
                    run: Effect.fnUntraced(function* (args: AgentSpawnArgs) {
                        const ended = yield* PubSub.subscribe(completions);
                        const { agentId, model } = yield* spawn(args);
                        const { answer, reason } = yield* PubSub.take(ended).pipe(Effect.repeat({ until: (turn) => turn.agentId === agentId }));
                        return { agentId, model, answer, reason };
                    }, Effect.scoped),
                },
                tool: { list: lift('tool.list', () => $.tool.list()), check: lift('tool.check', (args) => $.tool.check(args)) } satisfies Calls<'tool', 'check' | 'list'>,
                command: { list: lift('command.list', () => $.command.list()), run: lift('command.run', (args) => $.command.run(args)) } satisfies Calls<'command', 'list' | 'run'>,
                config: { list: lift('config.list', () => $.config.list()), set: lift('config.set', (args) => $.config.set(args)) } satisfies Calls<'config'>,
                settings: { read: (source?: SettingsSource) => call('settings.read', source ?? 'all', () => $.settings.read(source === undefined ? {} : { source })), get: setting },
                autoMemory: Effect.all(
                    {
                        disabled: Effect.flatMap(
                            call('env.get', 'CLAUDE_CODE_DISABLE_AUTO_MEMORY', () => $.env.get('CLAUDE_CODE_DISABLE_AUTO_MEMORY')),
                            readFlag,
                        ),
                        safeMode: Effect.flatMap(
                            call('env.get', 'CLAUDE_CODE_SAFE_MODE', () => $.env.get('CLAUDE_CODE_SAFE_MODE')),
                            readFlag,
                        ),
                        enabled: setting('autoMemoryEnabled'),
                        directory: setting('autoMemoryDirectory'),
                    },
                    { concurrency: 'unbounded' },
                ).pipe(
                    Effect.map(({ disabled, safeMode, enabled, directory }) => ({
                        isEnabled:
                            !Option.contains(safeMode, true) &&
                            disabled.pipe(
                                Option.map(Boolean.not),
                                Option.getOrElse(() => !Option.contains(enabled, false)),
                            ),
                        directory: Option.filter(directory, Predicate.isString),
                    })),
                ),
                model: {
                    complete: (request: ModelRequest) => call('model.complete', request.model ?? 'main', (signal) => $.model.complete(request, { signal })),
                    stream: (request: ModelRequest) => Channel.unwrap(Effect.map(Effect.abortSignal, (signal) => Channel.fromAsyncIterable($.model.stream(request, { signal }), ModError.from({ _tag: 'Failed', event: 'model.complete' }, request.model ?? 'main')))),
                    fork: (request: ModelForkRequest) => call('model.fork', 'main', (signal) => $.model.fork(request, { signal })),
                    classify: <const L extends readonly [string, string, ...string[]]>(text: string, labels: L) =>
                        Effect.map(
                            call('model.classify', labels.join(', '), () => $.model.classify(text, labels)),
                            (picked) => Array.findFirst<L[number]>(labels, (label) => label === picked),
                        ),
                },
                fs: {
                    stat: (path: string, options?: FsStatOptions) => systemCall('fs.stat', path, () => $.fs.stat(path, options)),
                    list: (path: string) => systemCall('fs.list', path, () => $.fs.list(path)),
                    writeIf: (path: string, data: string | FsBytes, ifVersion: number) => systemCall('fs.write', path, () => $.fs.write(path, data, { ifVersion })),
                    removeIf: (path: string, ifVersion: number) => systemCall('fs.remove', path, () => $.fs.remove(path, { ifVersion })),
                    ancestors: (request: FsAncestorsRequest) => systemCall('fs.ancestors', 'folders', () => $.fs.ancestors(request)),
                },
                process: { run: (argv: readonly [program: string, ...args: readonly string[]], init?: ProcessRunInit) => systemCall('process.run', argv[0], () => $.process.run(argv, init)) },
                wasm: { compile: (bytes: Uint8Array) => call('wasm.compile', ByteSize.format(ByteSize.bytes(bytes.byteLength)), () => $.wasm.compile(bytes)) },
                audio: { play: lift('audio.play', (clip, options) => $.audio.play(clip, options)), speak: lift('audio.speak', (text, options) => $.audio.speak(text, options)) } satisfies Calls<'audio'>,
                mcp: { call: lift('mcp.call', (server, tool, args) => $.mcp.call(server, tool, args)), connect: lift('mcp.connect', (server) => $.mcp.connect(server)) } satisfies Calls<'mcp'>,
                telemetry: { log: lift('telemetry.log', (entry) => $.telemetry.log(entry)), mark: lift('telemetry.mark', (entry) => $.telemetry.mark(entry)) } satisfies Calls<'telemetry'>,
                turn: { ...({ abort: lift('turn.abort', (turn) => $.turn.abort(turn)) } satisfies Calls<'turn'>), isRunning: (agentId?: string) => Effect.map(SubscriptionRef.get(running), HashSet.has(agentId)), running: SubscriptionRef.changes(running) },
                vcs: {
                    detect: lift('vcs.detect', (input) => $.vcs.detect(input)),
                    diff: lift('vcs.diff', (input) => $.vcs.diff(input)),
                    isolate: lift('vcs.isolate', (input) => $.vcs.isolate(input)),
                    list: lift('vcs.list', (input) => $.vcs.list(input)),
                    release: lift('vcs.release', (input) => $.vcs.release(input)),
                    status: lift('vcs.status', (input) => $.vcs.status(input)),
                } satisfies Calls<'vcs'>,
            },
        };
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeEngine };
