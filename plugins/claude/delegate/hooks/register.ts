import { mount } from '@rasm/claude-harness/mount';
import { Bash } from '@rasm/claude-harness/session/bash';
import { Detached } from '@rasm/claude-harness/session/detached';
import { Engine } from '@rasm/claude-harness/session/engine';
import { Format } from '@rasm/format/format';
import { ProcessTree } from '@rasm/process/tree';
import type { AgentReportResult, AgentStatus, On, ToolCallResult } from 'claude-code';
import { Array, ByteSize, Cache, Channel, Context, DateTime, Duration, Effect, Equal, Exit, FileSystem, Filter, Layer, Match, Option, Path, Predicate, Record, Result, Schedule, Schema, Stream, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const QUIET = { every: Duration.minutes(5), after: Duration.minutes(20) } as const;
const ANSWER = { bytes: ByteSize.mebibytes(4), token: /^\s*(?<word>\S{1,64})\s*$/v } as const;
const FORMAT = new Format({ locales: 'en' });
const LIVE: ReadonlySet<AgentStatus> = new Set(['pending', 'running', 'waiting', 'idle']);

// --- [TYPES] ---------------------------------------------------------------------------

class Run extends Schema.Opaque<Run>()(
    Schema.Struct({
        command: Schema.NonEmptyString.annotate({ description: 'One command: literal program, words, redirects, $(...) inside words, with no pipeline, list, &, or leading assignment' }),
        description: Schema.NonEmptyString.annotate({ description: 'Run name shown on its agent row' }),
        limit: Schema.DurationFromString.annotate({ description: 'Time the run ends after, as "90 minutes"' }),
    }),
) {}
const encodePrompt = Schema.encodeEffect(Schema.fromJsonString(Run));
const Fields = Schema.Record(Schema.String, Schema.Json);
const FieldsJson = Schema.fromJsonString(Fields);

const decodeLaunched = Schema.decodeUnknownOption(Engine.Launched);
const decodeFields = Schema.decodeEffect(FieldsJson);
const readFields = Schema.decodeOption(FieldsJson);
const isFields = Schema.is(Fields);

class Runner extends Context.Service<Runner>()('@rasm/delegate/hooks/register/Runner', {
    make: Effect.gen(function* () {
        const engine = yield* Engine;
        const { tool, agent } = yield* Option.all({ tool: Record.get(engine.plugin.tools, 'run'), agent: Record.get(engine.plugin.agents, 'run') }).pipe(Effect.fromOption, Effect.orDie);
        const types = yield* Cache.makeWith((id: string) => engine.agents.pipe(Effect.orElseSucceed(Record.empty), Effect.map(Record.get(id))), { capacity: Number.POSITIVE_INFINITY, timeToLive: (exit) => (Exit.isSuccess(exit) && Option.isSome(exit.value) ? Duration.infinity : Duration.zero) });
        return {
            tool,
            agent,
            runner: (loop: Option.Option<string>) =>
                loop.pipe(
                    Option.map((id) => Cache.get(types, id)),
                    Effect.transposeOption,
                    Effect.map((found) =>
                        found.pipe(
                            Option.flatten,
                            Option.filter(({ type }) => type === agent),
                            Option.map(Struct.get('id')),
                        ),
                    ),
                ),
        };
    }),
}) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* (command: string, agent: Option.Option<string>) {
    const opened = yield* Bash.use((bash) => bash.shell(agent));
    const script = yield* opened.read(command);
    const top = (yield* script.invocations).filter(({ contexts }) => Array.isReadonlyArrayEmpty(contexts));
    const commands = top.filter(({ program }) => program._tag !== 'Shell');
    const { stmts } = script.tree.syntax;
    const isSimpleCall = Predicate.isTupleOf(stmts, 1) && !stmts[0].negated && stmts[0].cmd?.type === 'CallExpr';
    const pipeline = top.some(({ stage }) => Option.isSome(stage));
    const background = top.some((call) => call.background);
    const refused = [
        { reason: 'no command', holds: Array.isReadonlyArrayEmpty(commands) },
        { reason: 'more than one command', holds: commands.length > 1 && commands.some(({ stage }) => Option.isNone(stage)) },
        { reason: 'pipeline', holds: pipeline },
        { reason: 'background command', holds: background },
        { reason: 'leading assignment in place of env', holds: top.some(({ assigns }) => Array.isReadonlyArrayNonEmpty(assigns)) },
        { reason: 'compound or multi-statement command', holds: Array.isReadonlyArrayNonEmpty(commands) && !isSimpleCall && !pipeline && !background },
        { reason: 'program named at run time', holds: commands.some(({ name }) => Option.isNone(name)) },
    ].flatMap(({ reason, holds }) => (holds ? [reason] : []));
    const files = Array.dedupe(top.flatMap((invocation) => [...invocation.writes, ...invocation.words.map(Struct.get('field'))].flatMap(({ text }) => text.pipe(Option.map(opened.path.resolve), Option.toArray))));
    const invoked = (Array.isReadonlyArrayEmpty(refused) ? Array.head(commands) : Option.none()).pipe(
        Option.flatMap(({ name, words }) =>
            name.pipe(
                Option.map((program) => {
                    const args = Array.filterMap(Array.drop(words, 1), Filter.fromPredicateOption(Struct.get('text')));
                    return { label: [program, ...Array.take(args, 1)].join(' '), model: Array.findFirstIndex(args, (word) => word === '-m' || word === '--model').pipe(Option.flatMap((at) => Array.get(args, at + 1))) };
                }),
            ),
        ),
    );
    return { script, launch: opened.command, cwd: opened.path.resolve(), refused, files, command: invoked };
});
const sample = Effect.fnUntraced(function* (pid: number) {
    const tree = yield* ProcessTree.read;
    const subtree = yield* Effect.fromOption(tree.subtree(pid));
    const [written, cpu] = yield* Effect.all([subtree.openWrites(), subtree.cpu()], { concurrency: 'unbounded' });
    return { processes: subtree.processes, cpu, write: Array.head(written) };
});
const describe = (held: Readonly<Record<string, Schema.Json>>, outer: boolean): readonly string[] =>
    Record.toEntries(held).flatMap(([key, value]) =>
        Match.value(value).pipe(
            Match.when(Match.string, (text) => [`${key} ${ANSWER.token.exec(text)?.groups?.['word'] ?? FORMAT.count(text.length, { one: 'char', other: 'chars' })}`]),
            Match.when(globalThis.Array.isArray, (items) => [`${key} ${FORMAT.count(items.length, { one: 'item', other: 'items' })}`]),
            Match.when(isFields, (inner) => (outer ? describe(inner, false).map((field) => `${key}.${field}`) : [`${key} ${FORMAT.count(Record.size(inner), { one: 'key', other: 'keys' })}`])),
            Match.orElse((scalar) => [`${key} ${String(scalar)}`]),
        ),
    );

// --- [ENTRY_POINTS] --------------------------------------------------------------------

function register(on: On) {
    mount(on, {
        layer: Runner.make.pipe(Layer.effect(Runner), Layer.merge(Layer.effect(Bash, Bash.make()))),
        hooks: {
            'turn.step': {
                match: { agentId: /./v },
                run: (e, next) =>
                    Effect.gen(function* () {
                        const [engine, { runner, tool }, detached] = yield* Effect.all([Engine, Runner, Detached]);
                        return yield* Option.match(yield* runner(Option.fromUndefinedOr(e.agentId)), {
                            onNone: () => Effect.succeed(next(e)),
                            onSome: Effect.fnUntraced(function* (agent) {
                                const messages = yield* engine.messages({ agent });
                                const held = yield* detached.find(agent);
                                const last = Array.findLast(messages, ({ toolUses }) => Array.findLast(toolUses, (use) => use.tool === tool));
                                return next.reply(
                                    e.index === 0 || Option.exists(last, ({ text, isError }) => text === undefined || (isError === true && Option.exists(held, ({ copy }) => copy !== detached.copy)))
                                        ? { answer: '', toolUses: [{ name: tool, input: yield* Effect.fromOption(Array.findFirst(messages, ({ role }) => role === 'user')).pipe(Effect.flatMap(({ text }) => decodeFields(text))) }] }
                                        : {
                                              answer: last.pipe(
                                                  Option.flatMapNullishOr(Struct.get('text')),
                                                  Option.getOrElse(() => 'run gave no verdict'),
                                              ),
                                              toolUses: [],
                                          },
                                );
                            }),
                        });
                    }).pipe(Channel.unwrap),
            },
            'session.start': (e, next) =>
                Effect.tap(next(e), () =>
                    Effect.gen(function* () {
                        const [engine, detached] = yield* Effect.all([Engine, Detached]);
                        const [children, agents] = yield* Effect.all([detached.children, engine.agents]);
                        yield* Effect.forEach(
                            children.filter(({ key }) => !Record.get(agents, key).pipe(Option.exists(({ status }) => LIVE.has(status)))),
                            detached.stop,
                            { concurrency: 'unbounded', discard: true },
                        );
                    }).pipe(Effect.ignore),
                ),
            'agent.report': (e, next) =>
                Effect.all([Runner, Detached]).pipe(
                    Effect.flatMap(([{ agent }, detached]) =>
                        e.subagentType === agent
                            ? Effect.gen(function* () {
                                  const [held, now] = yield* Effect.all([detached.find(e.agentId), DateTime.now]);
                                  yield* held.pipe(Option.map(detached.stop), Effect.transposeOption);
                                  return yield* e.status === 'stopped' && e.text === '' ? Option.match(held, { onNone: () => next(e), onSome: ({ name, pid, start }) => Effect.succeed<AgentReportResult>({ text: `${name} stopped after ${start.pipe(DateTime.distance(now), Duration.format)}, pid ${pid}` }) }) : next(e);
                              })
                            : next(e),
                    ),
                ),
            'tool.check': (e, next) => Effect.flatMap(Runner, ({ runner, tool }) => (e.tool === tool ? Effect.flatMap(runner(Option.fromUndefinedOr(e.agentId)), (held) => (Option.isSome(held) ? Effect.succeed({ decision: 'allow' as const }) : next(e))) : next(e))),
        },
        tools: {
            run: {
                input: Run,
                description: `Runs one outside agent command (codex exec, agy -p, any CLI agent) as a background agent and returns its agent id at once. The agent reports exit, time, model, each file the run wrote with its fields, and a failed run's last stderr line. A run ends at its limit, after ${Duration.format(QUIET.after)} with no process started or ended in its tree, no CPU use, and no write to its open files, or at TaskStop with the agent id`,
                isDeferred: true,
                run: Effect.fnUntraced(function* (input, e) {
                    const [engine, { runner, agent }] = yield* Effect.all([Engine, Runner]);
                    const requestedBy = Option.fromUndefinedOr(e.agentId);
                    return yield* Option.match(yield* runner(requestedBy), {
                        onNone: Effect.fnUntraced(function* () {
                            const [{ command, refused }, prompt] = yield* Effect.all([read(input.command, requestedBy), encodePrompt(input)]);
                            return yield* Option.match(command, {
                                onNone: () => Effect.succeed<ToolCallResult>({ deny: `run refuses the command: ${FORMAT.list(refused)}` }),
                                onSome: Effect.fnUntraced(function* ({ label }) {
                                    const [answer, limits, agents] = yield* Effect.all([engine.callTool({ tool: 'Agent', input: { subagent_type: agent, prompt, description: input.description }, ...Struct.pick(e, ['agentId']) }), engine.limits, engine.agents]);
                                    const running = `${FORMAT.number(Record.size(Record.filter(agents, ({ status }) => status === 'running')))} of ${FORMAT.count(limits.concurrent, { one: 'agent', other: 'agents' })} running`;
                                    return Option.match(decodeLaunched(answer), {
                                        onNone: () => ({ deny: `run started no agent for ${label}: ${answer.deny ?? answer.text ?? 'the Agent tool answered no agent id'}, ${running}` }),
                                        onSome: ({ result }) => ({ result: `started ${label} as agent ${result.agentId}, ${running}` }),
                                    });
                                }),
                            });
                        }),
                        onSome: Effect.fnUntraced(
                            function* (id) {
                                const [fs, path, detached] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Detached]);
                                const parsed = yield* read(input.command, Option.some(id));
                                const command = yield* Effect.fromOption(parsed.command);
                                const recorded = yield* detached.find(id);
                                const child = yield* Option.match(recorded, { onSome: detached.claim, onNone: () => parsed.launch(parsed.script).pipe(Effect.flatMap((launched) => detached.start({ key: id, name: command.label, command: launched }))) });
                                const { start } = child;
                                const report = (state: string, lines: readonly string[], end: DateTime.Utc): ToolCallResult => ({
                                    result: [`${command.model.pipe(Option.match({ onNone: () => command.label, onSome: (model) => `${command.label} on ${model}` }))} ${state} after ${start.pipe(DateTime.distance(end), Duration.format)}`, ...lines].join('\n'),
                                });
                                const ended = (state: string, lines: readonly string[]) =>
                                    detached.kill(child, 'SIGTERM').pipe(
                                        Effect.andThen(DateTime.now),
                                        Effect.map((end) => report(state, lines, end)),
                                    );
                                const exitReport = Detached.Ending.$match({
                                    Exited: Effect.fnUntraced(function* ({ code, end }) {
                                        const since = start.pipe(DateTime.startOf('second'), DateTime.toDate);
                                        const fresh = yield* Effect.filterMapEffect(parsed.files, (file) =>
                                            Effect.match(fs.stat(file), { onFailure: () => Result.failVoid, onSuccess: ({ type, mtime, size }) => (type === 'File' && Option.exists(mtime, (date) => date >= since) ? Result.succeed({ file, size }) : Result.failVoid) }),
                                        );
                                        const written = yield* Effect.forEach(
                                            fresh,
                                            Effect.fnUntraced(function* ({ file, size }) {
                                                const relative = path.relative(parsed.cwd, file);
                                                const facts = yield* ByteSize.isLessThanOrEqualTo(size, ANSWER.bytes)
                                                    ? Effect.map(fs.readFileString(file), (text) =>
                                                          Match.value({ held: Option.getOrUndefined(readFields(text)), word: ANSWER.token.exec(text)?.groups?.['word'] }).pipe(
                                                              Match.when({ held: Match.defined }, ({ held }) => Array.match(describe(held, true), { onEmpty: () => [], onNonEmpty: (fields) => [`fields ${FORMAT.list(fields)}`] })),
                                                              Match.when({ word: Match.string }, ({ word }) => [`text ${word}`]),
                                                              Match.orElse(() => {
                                                                  const count = Array.countBy(text.split('\n'), (line) => line.trim() !== '');
                                                                  return count === 0 ? [] : [FORMAT.count(count, { one: 'line', other: 'lines' })];
                                                              }),
                                                          ),
                                                      )
                                                    : Effect.succeed(Array.empty<string>());
                                                return [`wrote ${Option.match(path.resolveWithin(parsed.cwd, relative), { onNone: () => file, onSome: () => relative })}`, ByteSize.format(size), ...facts].join(', ');
                                            }),
                                        );
                                        const stderr = code === 0 ? Option.none<string>() : yield* fs.readFileString(child.stderr).pipe(Effect.map((text) => Array.findLast(text.split('\n'), (line) => line.trim() !== '')));
                                        return report(`exited ${code}`, [...written, ...Option.toArray(stderr).map((line) => `last stderr line: ${line}`)], end);
                                    }),
                                    Lost: () => DateTime.now.pipe(Effect.map((end) => report('failed', ['failure: the run ended with no exit status'], end))),
                                });
                                return yield* Effect.raceAll([
                                    detached.wait(child).pipe(
                                        Effect.map(exitReport),
                                        Effect.orElseSucceed(() => Effect.succeed<ToolCallResult>({ deny: `${command.label} runs on as pid ${child.pid}: this plugin copy stopped watching it, and the next one takes it over` })),
                                    ),
                                    DateTime.now.pipe(
                                        Effect.flatMap((now) => input.limit.pipe(Duration.subtract(DateTime.distance(start, now)), Duration.max(Duration.zero), Effect.sleep)),
                                        Effect.as(ended('ended at its limit', [])),
                                    ),
                                    Stream.fromEffectSchedule(sample(child.supervisor), Schedule.spaced(QUIET.every)).pipe(
                                        Stream.sliding(Math.round(Duration.toMillis(QUIET.after) / Duration.toMillis(QUIET.every)) + 1),
                                        Stream.filter((window) => window.every((each) => Equal.equals(each, Array.headNonEmpty(window)))),
                                        Stream.runHead,
                                        Effect.flatMap(Effect.fromOption),
                                        Effect.map((window) => {
                                            const { processes, cpu, write } = Array.lastNonEmpty(window);
                                            return ended('ended quiet', [
                                                `${FORMAT.count(processes.length, { one: 'process', other: 'processes' })} held unchanged at ${Duration.format(cpu)} of cpu time over ${Duration.format(QUIET.after)}`,
                                                ...Option.toArray(write).map(({ path: file, modified }) => `last write to ${file} at ${DateTime.formatIso(modified)}`),
                                            ]);
                                        }),
                                    ),
                                ]).pipe(Effect.flatten);
                            },
                            Effect.catch(({ message }) => Effect.succeed<ToolCallResult>({ deny: `${input.description} failed: ${message}` })),
                        ),
                    });
                }),
            },
        },
        agents: { run: { description: 'Runs one outside agent command and reports its verdict', prompt: 'Call run with your first message, then report its result.', background: true, omitClaudeMd: true, isOffered: false } },
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
