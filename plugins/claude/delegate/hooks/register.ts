import { runHook } from '@rasm/claude-mods/hooks/run';
import { superviseProcesses } from '@rasm/claude-mods/hooks/supervise-processes';
import { hookTurnStep } from '@rasm/claude-mods/hooks/turn-step';
import { Mod } from '@rasm/claude-mods/mod';
import { registerMod } from '@rasm/claude-mods/register';
import { Bash } from '@rasm/claude-mods/session/bash';
import { CurrentToolCall } from '@rasm/claude-mods/session/current-tool-call';
import { DetachedProcesses } from '@rasm/claude-mods/session/detached-processes';
import { Engine } from '@rasm/claude-mods/session/engine';
import { Format } from '@rasm/intl/format';
import { ProcessTable } from '@rasm/process/table';
import type { AgentStatus, On, PluginOptions } from 'claude-code';
import { Array, DateTime, Duration, Effect, FileSystem, Layer, Option, Path, Predicate, Record, Schema } from 'effect';
import { Tool, Toolkit } from 'effect/ai';
import { ChildProcessSpawner } from 'effect/process';
import { OutsideCommand } from '#/hooks/outside-command';

// --- [VALUES] --------------------------------------------------------------------------

const FORMAT = new Format({ locales: 'en' });
const LIVE: ReadonlySet<AgentStatus> = new Set(['pending', 'running', 'waiting', 'idle']);

// --- [TYPES] ---------------------------------------------------------------------------

const Run = Schema.Struct({
    command: Schema.NonEmptyString.annotate({ description: 'One command: literal program, words, redirects, $(...) inside words, with no pipeline, list, &, or leading assignment' }),
    description: Schema.NonEmptyString.annotate({ description: 'Run name shown on its agent row' }),
    limit: Schema.DurationFromString.annotate({ description: 'Time the run ends after, as "90 minutes"' }),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeRun = Schema.encodeEffect(Schema.fromJsonString(Run));
const decodeInput = Schema.decodeEffect(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Json)));

const isRunner = (agentId: string | undefined) => Engine.use((engine) => Effect.map(engine.agent.list, (agents) => agentId !== undefined && agents[agentId]?.type === engine.plugin.agents['run']));

const launch = Effect.fnUntraced(function* (input: typeof Run.Type, agentId: string | undefined) {
    const engine = yield* Engine;
    const [{ label }, prompt] = yield* Effect.all([OutsideCommand.read(input.command, agentId), encodeRun(input)]);
    const type = yield* Effect.fromOption(Record.get(engine.plugin.agents, 'run'));
    const id = yield* engine.agent.launch({ subagent_type: type, prompt, description: input.description, agentId });
    const [limits, agents] = yield* Effect.all([engine.agent.limits, engine.agent.list]);
    const running = Record.size(Record.filter(agents, ({ status }) => status === 'running'));
    return `started ${label} as agent ${id}, ${FORMAT.number(running)} of ${FORMAT.count(limits.concurrent, { one: 'agent', other: 'agents' })} running`;
});

const follow = Effect.fnUntraced(function* (input: typeof Run.Type, agentId: string) {
    const [detached, fs, path] = yield* Effect.all([DetachedProcesses, FileSystem.FileSystem, Path.Path]);
    const command = yield* OutsideCommand.read(input.command, agentId);
    const recorded = yield* detached.find(agentId);
    const child = yield* Option.match(recorded, { onSome: detached.claim, onNone: () => detached.start({ key: agentId, name: command.label, command: command.process }) });
    const report = (state: string, end: DateTime.Utc, lines: readonly string[]) => [`${[command.label, ...Option.toArray(command.model)].join(' on ')} ${state} after ${Duration.format(DateTime.distance(child.start, end))}`, ...lines].join('\n');
    const stopped = (state: string, lines: readonly string[] = []) =>
        Effect.andThen(
            detached.kill(child, 'SIGTERM'),
            Effect.map(DateTime.now, (end) => report(state, end, lines)),
        );
    const ended = DetachedProcesses.Ending.$match({
        Lost: () => Effect.map(DateTime.now, (end) => report('failed', end, ['failure: the run ended with no exit status'])),
        Exited: Effect.fnUntraced(function* ({ code, end }) {
            const written = yield* command.written(child.start);
            const stderr = code === 0 ? '' : yield* fs.readFileString(path.join(child.folder, 'stderr'));
            const last = Array.findLast(stderr.split('\n'), (line) => line.trim() !== '');
            return report(`exited ${code}`, end, [...written, ...Option.toArray(last).map((line) => `last stderr line: ${line}`)]);
        }),
    });
    const elapsed = Effect.map(DateTime.now, (now) => DateTime.distance(child.start, now));
    const outcome = yield* Effect.raceAll([
        Effect.match(detached.wait(child), { onSuccess: ended, onFailure: () => Effect.fail(`${command.label} runs on as pid ${child.pid}: this plugin copy stopped watching it, and the next one takes it over`) }),
        Effect.flatMap(elapsed, (spent) => input.limit.pipe(Duration.subtract(spent), Duration.max(Duration.zero), Effect.sleep)).pipe(Effect.as(stopped('ended at its limit'))),
        Effect.map(OutsideCommand.quieted(child.supervisor), (lines) => stopped('ended quiet', lines)),
    ]);
    return yield* outcome;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const toolkit = Toolkit.make(
    Tool.make('run', {
        description: `Runs one outside agent command (codex exec, agy -p, any CLI agent) as a background agent and returns its agent id at once. The agent reports exit, time, model, each file the run wrote with its fields, and a failed run's last stderr line. A run ends at its limit, after ${Duration.format(OutsideCommand.quiet.after)} with no process started or ended in its tree, no CPU use, and no write to its open files, or at TaskStop with the agent id`,
        parameters: Run,
        success: Schema.String,
        failure: Schema.String,
        dependencies: [Bash, ChildProcessSpawner.ChildProcessSpawner, DetachedProcesses, Engine, FileSystem.FileSystem, Path.Path, CurrentToolCall, ProcessTable],
    }).annotate(Tool.DeferLoading, true),
);

const mod = new Mod({
    toolkit,
    agents: { run: { description: 'Runs one outside agent command and reports its verdict', prompt: 'Call run with your first message, then report its result.', background: true, omitClaudeMd: true, isOffered: false } },
    layer: toolkit
        .toLayer({
            run: (input) =>
                Effect.gen(function* () {
                    const { agentId } = yield* CurrentToolCall;
                    return yield* agentId !== undefined && (yield* isRunner(agentId)) ? follow(input, agentId) : launch(input, agentId);
                }).pipe(Effect.mapError((failure) => `${input.description} failed: ${Predicate.isString(failure) ? failure : failure.message}`)),
        })
        .pipe(Layer.provideMerge(Layer.merge(Bash.layer, DetachedProcesses.layer))),
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

function register(on: On, options: PluginOptions) {
    registerMod(on, options, mod);
    superviseProcesses(on, mod);
    on('session.start', ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.tap(
                proceed(e),
                Effect.gen(function* () {
                    const [engine, detached] = yield* Effect.all([Engine, DetachedProcesses]);
                    const [children, agents] = yield* Effect.all([detached.list, engine.agent.list]);
                    yield* Effect.forEach(
                        children.filter(({ key }) => !Option.exists(Record.get(agents, key), ({ status }) => LIVE.has(status))),
                        detached.stop,
                        { concurrency: 'unbounded', discard: true },
                    );
                }).pipe(Effect.ignore({ log: 'Warn', message: 'ending orphaned runs failed' })),
            ),
        ),
    );
    hookTurnStep(on, { agentId: /./v }, mod, (e, { proceed, reply }) =>
        Effect.gen(function* () {
            const { agentId = '' } = e;
            const [engine, detached] = yield* Effect.all([Engine, DetachedProcesses]);
            const isRun = yield* isRunner(agentId);
            const [messages, held] = isRun ? yield* Effect.all([engine.session.messages({ agentId }), detached.find(agentId)]) : [[], Option.none()];
            const tool = engine.plugin.tools['run'] ?? '';
            const last = Array.findLast(messages, ({ toolUses }) => Array.findLast(toolUses, (use) => use.tool === tool));
            const isDue = e.index === 0 || Option.exists(last, ({ text, isError }) => text === undefined || (isError === true && Option.exists(held, ({ loadId }) => loadId !== detached.loadId)));
            const first = Array.findFirst(messages, ({ role }) => role === 'user');
            const toolUses = isRun && isDue ? [{ name: tool, input: yield* Effect.flatMap(Effect.fromOption(first), ({ text }) => decodeInput(text)) }] : [];
            const verdict = Option.getOrElse(
                Option.flatMapNullishOr(last, ({ text }) => text),
                () => 'run gave no verdict',
            );
            return isRun ? reply(isDue ? { toolUses } : { answer: verdict }) : proceed(e);
        }),
    );
    on('agent.report', ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.gen(function* () {
                const [engine, detached] = yield* Effect.all([Engine, DetachedProcesses]);
                const [held, now] = yield* Effect.all([e.subagentType === engine.plugin.agents['run'] ? detached.find(e.agentId) : Effect.succeedNone, DateTime.now]);
                yield* Option.match(held, { onNone: () => Effect.void, onSome: detached.stop });
                const isCut = e.status === 'stopped' && e.text === '';
                return yield* Option.match(held, { onSome: ({ name, pid, start }) => (isCut ? Effect.succeed({ text: `${name} stopped after ${Duration.format(DateTime.distance(start, now))}, pid ${pid}` }) : proceed(e)), onNone: () => proceed(e) });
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
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
