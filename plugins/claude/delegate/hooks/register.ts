import { runHook } from '@rasm/claude-mods/hooks/run';
import { hookTurnStep } from '@rasm/claude-mods/hooks/turn-step';
import { Mod } from '@rasm/claude-mods/mod';
import { registerMod } from '@rasm/claude-mods/register';
import { Bash } from '@rasm/claude-mods/session/bash';
import { CurrentToolCall } from '@rasm/claude-mods/session/current-tool-call';
import { DetachedProcesses } from '@rasm/claude-mods/session/detached-processes';
import { Engine } from '@rasm/claude-mods/session/engine';
import { Format } from '@rasm/intl/format';
import type { AgentStatus, On, PluginOptions } from 'claude-code';
import { Array, Cause, DateTime, Duration, Effect, FileSystem, flow, Layer, Option, Path, Predicate, Result, Schema, Stream } from 'effect';
import { Tool, Toolkit } from 'effect/ai';
import { ExternalCommand } from '#/hooks/external-command';

// --- [VALUES] --------------------------------------------------------------------------

const FORMAT = new Format({ locales: 'en' });
const ACTIVE_STATUSES: ReadonlySet<AgentStatus> = new Set(['pending', 'running', 'waiting', 'idle']);

// --- [TYPES] ---------------------------------------------------------------------------

const Run = Schema.Struct({
    command: Schema.NonEmptyString.annotate({ description: 'One command: literal program, words, redirects, $(...) inside words, with no pipeline, list, &, or leading assignment' }),
    description: Schema.NonEmptyString.annotate({ description: 'Run name shown on its agent row' }),
    timeout: Schema.DurationFromString.annotate({ description: 'Time the run ends after, as "90 minutes"' }),
    quiet: Schema.DurationFromString.annotate({ description: 'Time the run ends after once nothing in it moves, "20 minutes" unless stated, longer for a program that waits on another machine' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed('20 minutes'))),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeRun = Schema.encodeEffect(Schema.fromJsonString(Run));
const decodeInput = Schema.decodeEffect(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Json)));

const isRunner = (agentId: string | undefined) => (agentId === undefined ? Effect.succeed(false) : Engine.use(({ agent, plugin }) => Effect.map(agent.list(), (agents) => agents.some(({ id, type }) => id === agentId && type === plugin.agents['run']))));

const launch = Effect.fnUntraced(function* (input: typeof Run.Type, agentId: string | undefined) {
    const engine = yield* Engine;
    const [{ label }, prompt] = yield* Effect.all([ExternalCommand.read(input.command, agentId), encodeRun(input)]);
    const launched = yield* Effect.result(engine.agent.launch({ subagent_type: 'run', prompt, description: input.description, agentId }));
    const [limits, agents] = yield* Effect.all([engine.agent.limits(), engine.agent.list()]);
    const running = agents.filter(({ status }) => status === 'running').length;
    const load = `${FORMAT.number(running)} of ${FORMAT.count(limits.concurrent, { one: 'agent', other: 'agents' })} running`;
    return yield* Effect.fromResult(Result.mapBoth(launched, { onFailure: ({ message }) => `started no agent for ${label}: ${message}, ${load}`, onSuccess: (id) => `started ${label} as agent ${id}, ${load}` }));
});

const follow = Effect.fnUntraced(function* (input: typeof Run.Type, agentId: string) {
    const [detached, fs] = yield* Effect.all([DetachedProcesses, FileSystem.FileSystem]);
    const command = yield* ExternalCommand.read(input.command, agentId);
    const child = yield* Effect.flatMap(detached.find(agentId), Option.match({ onSome: Effect.succeed, onNone: () => detached.start({ key: agentId, name: command.label, command: command.process }) }));
    const report = (state: string, end: DateTime.Utc, lines: readonly string[]) => [`${[command.label, ...Option.toArray(command.model)].join(' on ')} ${state} after ${Duration.format(DateTime.distance(child.start, end))}`, ...lines].join('\n');
    const stop = detached.stop(child);
    const cleanup = Effect.ignore(stop, { log: 'Warn', message: 'cleanup after run failed' });
    const stopAndReport = (state: string, lines: readonly string[] = []) =>
        Effect.andThen(
            stop,
            Effect.map(DateTime.now, (end) => report(state, end, lines)),
        );
    const reportOutcome = (exit: Effect.Success<ReturnType<typeof detached.wait>>) =>
        Option.match(exit, {
            onNone: () =>
                Effect.ensuring(
                    Effect.map(DateTime.now, (end) => report('failed', end, ['failure: the run ended with no exit status'])),
                    cleanup,
                ),
            onSome: (outcome) =>
                'code' in outcome
                    ? Effect.gen(function* () {
                          const { code, end } = outcome;
                          const writes = yield* command.describeWrites(child.start);
                          const last = yield* code === 0
                              ? Effect.succeedNone
                              : fs.stream(child.stderr).pipe(
                                    Stream.decodeText,
                                    Stream.splitLines,
                                    Stream.map((line) => line.trim()),
                                    Stream.filter((line) => line !== ''),
                                    Stream.runLast,
                                );
                          return report(`exited ${code}`, end, [...writes, ...Option.toArray(last).map((line) => `last stderr line: ${line}`)]);
                      }).pipe(Effect.ensuring(cleanup))
                    : stopAndReport('ended idle', [
                          `${FORMAT.count(outcome.count, { one: 'process', other: 'processes' })} held unchanged at ${Duration.format(outcome.cpu)} of cpu time over ${Duration.format(input.quiet)}`,
                          ...Array.fromNullishOr(outcome.write).map(({ path, modified }) => `last write to ${path} at ${DateTime.formatIso(modified)}`),
                      ]),
        });
    const elapsed = Effect.map(DateTime.now, (now) => DateTime.distance(child.start, now));
    const outcome = yield* Effect.raceAll([
        detached
            .wait(child, input.quiet)
            .pipe(Effect.retry({ while: (error) => error._tag === 'ProcessError' && error.reason._tag === 'Signaled' }), Effect.match({ onSuccess: reportOutcome, onFailure: ({ message }) => Effect.andThen(cleanup, Effect.fail(`${command.label} as pid ${child.pid} is no longer watched: ${message}`)) })),
        Effect.flatMap(elapsed, (elapsedTime) => input.timeout.pipe(Duration.subtract(elapsedTime), Duration.max(Duration.zero), Effect.sleep)).pipe(Effect.as(stopAndReport('ended at its timeout'))),
    ]);
    return yield* outcome;
});

const answerStep = Effect.fnUntraced(function* (agentId: string, index: number) {
    const [engine, detached] = yield* Effect.all([Engine, DetachedProcesses]);
    const [messages, child] = yield* Effect.all([engine.session.messages({ agentId }), detached.find(agentId)]);
    const tool = engine.plugin.tools['run'] ?? '';
    const last = Array.findLast(messages, ({ toolUses }) => Array.findLast(toolUses, (use) => use.tool === tool));
    const isHandedOver = Option.exists(child, ({ loadId }) => loadId !== detached.loadId);
    const isDue = index === 0 || Option.exists(last, ({ text, isError }) => text === undefined || (isError === true && isHandedOver));
    const ask = Effect.fromOption(Array.findFirst(messages, ({ role }) => role === 'user')).pipe(
        Effect.flatMap(({ text }) => decodeInput(text)),
        Effect.tap(Option.match(child, { onNone: () => Effect.void, onSome: detached.claim })),
        Effect.match({ onSuccess: (input) => ({ toolUses: [{ name: tool, input }] }), onFailure: ({ message }) => ({ answer: `run was not started: ${message}` }) }),
    );
    const verdict = Option.getOrElse(
        Option.flatMapNullishOr(last, ({ text }) => text),
        () => 'run gave no verdict',
    );
    return yield* isDue ? ask : Effect.succeed({ answer: verdict });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const toolkit = Toolkit.make(
    Tool.make('run', {
        description:
            'Runs one external command in the background and returns its agent id. The agent reports exit status, time, model, detected output files and the last stderr line on failure. It stops at the timeout, on TaskStop with the agent id, or when samples of the process tree, CPU time and open files for writing stay unchanged throughout the quiet interval.',
        parameters: Run,
        success: Schema.String,
        failure: Schema.String,
        dependencies: [Bash, DetachedProcesses, Engine, FileSystem.FileSystem, Path.Path, CurrentToolCall],
    }).annotate(Tool.DeferLoading, true),
);

const mod = new Mod({
    toolkit,
    agents: { run: { description: 'Runs one external agent command and reports its verdict', prompt: 'Call run with your first message, then report its result.', background: true, omitClaudeMd: true, isOffered: false } },
    layer: toolkit
        .toLayer({
            run: (input) =>
                Effect.gen(function* () {
                    const { agentId } = yield* CurrentToolCall;
                    return yield* agentId !== undefined && (yield* isRunner(agentId)) ? follow(input, agentId) : launch(input, agentId);
                }).pipe(Effect.mapError((failure) => `${input.description} failed: ${Predicate.isString(failure) ? failure : failure.message}`)),
        })
        .pipe(
            Layer.provideMerge(
                Layer.mergeAll(
                    Bash.layer({
                        programs: [
                            {
                                name: 'codex',
                                inherited: [
                                    '-a|--ask-for-approval= --add-dir= --approvals-reviewer= --base= -C|--cd= --color= --commit= -c|--config= --cyber-access-program= --disable= --effort= --enable= --env= -i|--image=... --local-provider=',
                                    '-m|--model= -o|--output-last-message= --output-schema= -p|--profile= --reasoning-summary= --remote= --remote-auth-token-env= -s|--sandbox= --service-tier= --thread-source= --title= --verbosity= --web-search=',
                                ].join(' '),
                                commands: [{ name: 'exec', aliases: ['e'], commands: [{ name: 'resume' }, { name: 'fork' }, { name: 'review' }] }, { name: 'review' }],
                            },
                        ],
                    }),
                    DetachedProcesses.layer,
                ),
            ),
        ),
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const register = (on: On, options: PluginOptions) => {
    registerMod(on, options, mod);
    on('session.start', ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.tap(
                proceed(e),
                Effect.gen(function* () {
                    const [engine, detached] = yield* Effect.all([Engine, DetachedProcesses]);
                    const active = new Set((yield* engine.agent.list()).filter(({ status }) => ACTIVE_STATUSES.has(status)).map(({ id }) => id));
                    yield* detached.stopSession((key) => !active.has(key));
                }).pipe(Effect.ignore({ log: 'Warn', message: 'ending orphaned runs failed' })),
            ),
        ),
    );
    hookTurnStep(on, { agentId: /./v }, mod, ({ agentId = '', index }, { reply }) => Effect.flatMap(isRunner(agentId), (isOwn) => (isOwn ? Effect.map(answerStep(agentId, index), flow(reply, Option.some)) : Effect.succeedNone)));
    on('agent.report', ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.gen(function* () {
                const [engine, detached] = yield* Effect.all([Engine, DetachedProcesses]);
                const child = yield* e.status === 'stopped' && e.subagentType === engine.plugin.agents['run'] ? detached.stop(e.agentId).pipe(Effect.catch((error) => Effect.andThen(Effect.logWarning('ending reported run failed', Cause.fail(error)), Effect.succeedNone))) : Effect.succeedNone;
                const stopped = e.text === '' ? child : Option.none();
                return yield* Option.match(stopped, { onNone: () => proceed(e), onSome: ({ name, pid, start }) => Effect.map(DateTime.now, (now) => ({ text: `${name} stopped after ${Duration.format(DateTime.distance(start, now))}, pid ${pid}` })) });
            }),
        ),
    );
    on('tool.check', { agentId: /./v }, ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.flatMap(
                Engine.use((engine) => (engine.plugin.tools['run'] === e.tool ? isRunner(e.agentId) : Effect.succeed(false))),
                (isOwn) => (isOwn ? Effect.succeed({ decision: 'allow' as const }) : proceed(e)),
            ),
        ),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
