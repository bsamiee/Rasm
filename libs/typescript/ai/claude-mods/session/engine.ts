import type { AgentSpawnArgs, Args, ClassifyOptions, CommandSpec, EngineInterface, Frozen, HttpInit, ToolSpec, UiLogOptions } from 'claude-code';
import { Array, Boolean, Cause, Config, ConfigProvider, Context, Effect, FiberSet, Formatter, flow, HashSet, Option, Predicate, PubSub, Record, Ref, Schema, Struct, SubscriptionRef } from 'effect';
import { ModError } from '#/errors';
import type { makeCalls } from '#/host/make-calls';
import { SessionState } from '#/host/session-state';

// --- [TYPES] ---------------------------------------------------------------------------

type Specs<A> = Record.ReadonlyRecord<string, Omit<A, 'name'>>;

const Launched = Schema.Struct({ agentId: Schema.String });
const RequestInit = Context.Reference<Omit<HttpInit, 'body' | 'headers' | 'method'>>('@rasm/claude-mods/session/engine/RequestInit', { defaultValue: () => ({}) });

class Engine extends Context.Service<Engine>()('@rasm/claude-mods/session/engine', {
    make: Effect.fnUntraced(function* (calls: ReturnType<typeof makeCalls>, declared: { readonly tools: Specs<ToolSpec>; readonly commands: Specs<CommandSpec>; readonly agents: Specs<Parameters<EngineInterface['agent']['register']>[0]> }) {
        const { running, compactions, completions, endings } = yield* SessionState;
        const [background, blockedStops] = yield* Effect.all([FiberSet.make<void, never>(), Ref.make(HashSet.empty<readonly [session: string, agent: string | undefined, reason: string]>())]);
        const [tools, commands] = yield* Effect.all([registerAll(declared.tools, flow(calls.tool.register, Effect.map(Struct.get('tool')))), registerAll(declared.commands, flow(calls.command.register, Effect.map(Struct.get('command'))))], { concurrency: 'unbounded' });
        const agents = yield* registerAll(declared.agents, (spec) => Effect.map(calls.agent.register({ ...spec, ...(spec.tools !== undefined && { tools: spec.tools.map((tool) => tools[tool] ?? tool) }) }), Struct.get('agent')));
        const spawn = (args: AgentSpawnArgs) => calls.agent.spawn({ ...args, ...(args.subagentType !== undefined && { subagentType: agents[args.subagentType] ?? args.subagentType }) });
        const log = (text: string, options?: UiLogOptions) =>
            options === undefined
                ? calls.session.surfaces().pipe(
                      Effect.orElseSucceed(Array.empty),
                      Effect.flatMap((surfaces) => calls.ui.log(text, { to: Array.isReadonlyArrayEmpty(surfaces) ? 'debug' : 'transcript' })),
                  )
                : calls.ui.log(text, options);
        return {
            ...calls,
            plugin: { ...calls.plugin, tools, commands, agents },
            tool: { ...calls.tool, register: flow(calls.tool.register, scopeRegistration, Effect.map(Struct.get('tool'))) },
            command: { ...calls.command, register: flow(calls.command.register, scopeRegistration, Effect.map(Struct.get('command'))) },
            agent: {
                ...calls.agent,
                register: flow(calls.agent.register, scopeRegistration, Effect.map(Struct.get('agent'))),
                spawn,
                launch: ({ agentId, ...input }: { readonly subagent_type: string; readonly description: string; readonly prompt: string; readonly agentId?: string | undefined }) =>
                    Effect.flatMap(calls.agent.call({ tool: 'Agent', input: { ...input, subagent_type: agents[input.subagent_type] ?? input.subagent_type }, ...(agentId !== undefined && { agentId }) }), ({ result, text }) =>
                        Effect.mapBoth(decodeLaunched(result), { onSuccess: Struct.get('agentId'), onFailure: ModError.from({ _tag: 'InvalidReply', detail: text ?? Formatter.format(result) }, input.subagent_type) }),
                    ),
                run: Effect.fnUntraced(function* (args: AgentSpawnArgs) {
                    const turns = yield* PubSub.subscribe(completions);
                    const { agentId, ...reply } = yield* spawn(args);
                    yield* agentId === undefined ? ModError.of({ _tag: 'InvalidReply', detail: 'no agent id' }, args.subagentType ?? 'agent') : Effect.void;
                    const { answer, reason } = yield* PubSub.take(turns).pipe(Effect.repeat({ until: (turn) => turn.agentId === agentId }));
                    return { agentId, ...reply, answer, reason };
                }, Effect.scoped),
            },
            session: {
                ...calls.session,
                onCompact: addHandler(compactions, 'work after a compaction failed'),
                onEnd: addHandler(endings, 'work at the end of the session failed'),
                waitUntil: <A, E, R>(work: Effect.Effect<A, E, R>, { label }: { readonly label: string }) =>
                    Effect.flatMap(FiberSet.runtimePromise(background)<R>(), (run) => {
                        const logged = Effect.catchCause(work, (cause) => Effect.andThen(Effect.logWarning(`${label} failed`, cause), Cause.hasInterruptsOnly(cause) ? Effect.void : log(`${label} failed: ${Cause.prettyErrors(cause).map(Struct.get('message')).join('; ')}`)));
                        return calls.session.waitUntil(run(Effect.asVoid(logged)), { label });
                    }),
                claimStop: ({ session_id, agent_id, stop_hook_active }: Pick<Frozen<Args<'classic.SubagentStop'>>, 'session_id' | 'stop_hook_active'> & { readonly agent_id?: string }, reason: string) => {
                    const claim = [session_id, agent_id, reason] as const;
                    return Ref.modify(blockedStops, (claims) => (stop_hook_active ? [false, claims] : [!HashSet.has(claims, claim), HashSet.add(claims, claim)]));
                },
            },
            turn: { ...calls.turn, isRunning: (agentId?: string) => Effect.map(SubscriptionRef.get(running), HashSet.has(agentId)), running: SubscriptionRef.changes(running) },
            model: { ...calls.model, classify: <const L extends readonly [string, string, ...string[]]>(text: string, labels: L, options?: ClassifyOptions) => Effect.map(calls.model.classify(text, labels, options), (picked) => Array.findFirst<L[number]>(labels, (label) => label === picked)) },
            ui: { ...calls.ui, log },
            autoMemory: Effect.all(
                { disabled: Effect.flatMap(calls.env.CLAUDE_CODE_DISABLE_AUTO_MEMORY(), readFlag), safeMode: Effect.flatMap(calls.env.CLAUDE_CODE_SAFE_MODE(), readFlag), enabled: calls.settings.read({ key: 'autoMemoryEnabled' }), directory: calls.settings.read({ key: 'autoMemoryDirectory' }) },
                { concurrency: 'unbounded' },
            ).pipe(
                Effect.map(({ disabled, safeMode, enabled, directory }) => ({
                    isEnabled:
                        !Option.contains(safeMode, true) &&
                        disabled.pipe(
                            Option.map(Boolean.not),
                            Option.getOrElse(() => enabled !== false),
                        ),
                    directory: Option.liftPredicate(directory, Predicate.isString),
                })),
            ),
        };
    }),
}) {
    static readonly RequestInit = RequestInit;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeLaunched = Schema.decodeUnknownEffect(Launched);
const flag = Config.Boolean();
const readFlag = (value: string | undefined) => Effect.option(flag.parse(ConfigProvider.fromUnknown(value)));

const addHandler =
    <A>(handlers: Ref.Ref<HashSet.HashSet<(fact: A) => Effect.Effect<void>>>, message: string) =>
    <R>(run: (fact: A) => Effect.Effect<unknown, object, R>) =>
        Effect.flatMap(Effect.context<R>(), (context) => {
            const handler = (fact: A) => run(fact).pipe(Effect.ignore({ log: 'Warn', message }), Effect.provideContext(context));
            return Effect.acquireRelease(Ref.update(handlers, HashSet.add(handler)), () => Ref.update(handlers, HashSet.remove(handler)));
        });

const registerAll = <Spec extends object>(specs: Record.ReadonlyRecord<string, Spec>, register: (spec: NoInfer<Spec> & { readonly name: string }) => Effect.Effect<string, ModError>) =>
    Effect.forEach(
        Record.toEntries(specs),
        ([key, spec]) =>
            register({ ...spec, name: key }).pipe(
                Effect.map((name) => [key, name] as const),
                Effect.tapError((error) => Effect.logWarning('registration failed', Cause.fail(error))),
                Effect.option,
            ),
        { concurrency: 'unbounded' },
    ).pipe(Effect.map(flow(Array.getSomes, Record.fromEntries)));

const scopeRegistration = <A extends { readonly dispose: () => Promise<void> }>(registration: Effect.Effect<A, ModError>) => Effect.acquireRelease(registration, ({ dispose }) => Effect.ignoreCause(Effect.promise(dispose), { log: 'Warn', message: 'registration not taken back' }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Engine };
