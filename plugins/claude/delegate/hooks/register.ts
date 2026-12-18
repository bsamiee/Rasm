import { mount } from '@rasm/claude-harness/mount';
import { Bash } from '@rasm/claude-harness/session/bash';
import { Detached } from '@rasm/claude-harness/session/detached';
import { Engine } from '@rasm/claude-harness/session/engine';
import { Format } from '@rasm/format/format';
import { ProcessTree } from '@rasm/process/tree';
import type { AgentReportResult, AgentStatus, On, SessionMessage, ToolCallResult } from 'claude-code';
import { Array, ByteSize, Cache, Channel, Context, Data, DateTime, Duration, Effect, Equal, Exit, FileSystem, Filter, Layer, Match, Option, Path, Predicate, Record, Result, Schedule, Schema, Stream, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Ending = Data.TaggedEnum<{ Exited: { readonly code: number; readonly end: DateTime.Utc }; Failed: { readonly reason: string }; Limit: object; Quiet: { readonly sample: Effect.Success<ReturnType<typeof sample>> }; Cut: object }>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const QUIET = { every: Duration.minutes(5), after: Duration.minutes(20) } as const;
const ANSWER = { bytes: ByteSize.mebibytes(4), token: /^\s*(?<word>\S{1,64})\s*$/v } as const;
const FORMAT = new Format({});
const LIVE: ReadonlySet<AgentStatus> = new Set(['pending', 'running', 'waiting', 'idle']);

// --- [MODELS] --------------------------------------------------------------------------

const Ending = Data.taggedEnum<Ending>();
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

class Command extends Schema.Class<Command, { readonly brand: unique symbol }>('Command')({ program: Schema.String, words: Schema.Array(Schema.String) }) {
    get label(): string {
        return [this.program, ...Array.take(this.words, 1)].join(' ');
    }

    get model(): Option.Option<string> {
        return Option.flatMap(
            Array.findFirstIndex(this.words, (word) => word === '-m' || word === '--model'),
            (at) => Array.get(this.words, at + 1),
        );
    }
}

const decodeLaunched = Schema.decodeUnknownOption(Engine.Launched);
const decodeFields = Schema.decodeEffect(FieldsJson);
const readFields = Schema.decodeOption(FieldsJson);
const isFields = Schema.is(Fields);

// --- [SERVICES] ------------------------------------------------------------------------

class Runner extends Context.Service<Runner, { readonly tool: string; readonly agent: string; readonly runner: (agent: Option.Option<string>) => Effect.Effect<Option.Option<string>> }>()('@rasm/delegate/hooks/register/Runner') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* (command: string, agent: Option.Option<string>) {
    const opened = yield* Bash.use((bash) => bash.shell(agent));
    const script = yield* opened.read(command);
    const top = (yield* script.invocations).filter(({ within }) => Array.isReadonlyArrayEmpty(within));
    const { stmts } = script.tree.syntax;
    const isSimpleCall = Predicate.isTupleOf(stmts, 1) && !stmts[0].background && !stmts[0].negated && stmts[0].cmd?.type === 'CallExpr';
    const refused = [
        { reason: 'no command', holds: Array.isReadonlyArrayEmpty(top) },
        { reason: 'more than one command', holds: top.length > 1 && top.some(({ stage }) => Option.isNone(stage)) },
        { reason: 'pipeline', holds: top.some(({ stage }) => Option.isSome(stage)) },
        { reason: 'background command', holds: top.some(({ background }) => background) },
        { reason: 'leading assignment in place of env', holds: top.some(({ assigns }) => Array.isReadonlyArrayNonEmpty(assigns)) },
        { reason: 'compound or multi-statement command', holds: Array.isReadonlyArrayNonEmpty(top) && !isSimpleCall && !top.some(({ stage }) => Option.isSome(stage)) && !top.some(({ background }) => background) },
        { reason: 'program named at run time', holds: top.some(({ name }) => Option.isNone(name)) },
    ].flatMap(({ reason, holds }) => (holds ? [reason] : []));
    const files = Array.dedupe(top.flatMap((invocation) => [...invocation.writes, ...invocation.words.map(Struct.get('field'))].flatMap(({ text }) => text.pipe(Option.map(opened.path.resolve), Option.toArray))));
    const invoked = Option.flatMap(Array.head(top), (invocation) => Option.map(invocation.name, (program) => Command.make({ program, words: Array.filterMap(Array.drop(invocation.words, 1), Filter.fromPredicateOption(Struct.get('text'))) })));
    return { script, launch: opened.command, cwd: opened.path.resolve(), refused, files, command: Array.isReadonlyArrayEmpty(refused) ? invoked : Option.none() };
});
const sample = Effect.fnUntraced(function* (pid: number) {
    const tree = yield* ProcessTree.read;
    const subtree = yield* Effect.fromOption(tree.subtree(pid));
    const [written, cpu] = yield* Effect.all([subtree.openWrites(), subtree.cpu()], { concurrency: 'unbounded' });
    return { processes: subtree.processes, cpu, write: Array.head(written) };
});
const describe = (held: Readonly<Record<string, Schema.Json>>, outer: boolean): readonly string[] =>
    Record.collect(held, (key, value) =>
        Match.value(value).pipe(
            Match.when(Match.string, (text) => [`${key} ${ANSWER.token.exec(text)?.groups?.['word'] ?? FORMAT.count(text.length, { one: 'char', other: 'chars' })}`]),
            Match.when(globalThis.Array.isArray, (items) => [`${key} ${FORMAT.count(items.length, { one: 'item', other: 'items' })}`]),
            Match.when(isFields, (inner) => (outer ? describe(inner, false).map((field) => `${key}.${field}`) : [`${key} ${FORMAT.count(Record.size(inner), { one: 'key', other: 'keys' })}`])),
            Match.orElse((scalar) => [`${key} ${String(scalar)}`]),
        ),
    ).flat();

// --- [COMPOSITION] ---------------------------------------------------------------------

const layer = Layer.effect(
    Runner,
    Effect.gen(function* () {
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
                    Effect.map(Option.flatten),
                    Effect.map(Option.filter(({ type }) => type === agent)),
                    Effect.map(Option.map(Struct.get('id'))),
                ),
        };
    }),
).pipe(Layer.merge(Layer.effect(Bash, Bash.make())));

function register(on: On) {
    mount(on, {
        layer,
        hooks: {
            'turn.step': {
                match: { agentId: /./v },
                run: (e, next) =>
                    Effect.gen(function* () {
                        const [engine, { runner, tool }, detached] = yield* Effect.all([Engine, Runner, Detached]);
                        return yield* Option.match(yield* runner(Option.fromUndefinedOr(e.agentId)), {
                            onNone: () => Effect.succeed(next(e)),
                            onSome: Effect.fnUntraced(function* (agent) {
                                const messages: readonly SessionMessage[] = yield* engine.messages({ agent });
                                const held = yield* detached.find(agent);
                                const last = Array.findLast(messages.flatMap(Struct.get('toolUses')), (use) => use.tool === tool);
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
                            (child) => detached.kill(child, 'SIGTERM').pipe(Effect.andThen(detached.release(child))),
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
                                  yield* held.pipe(
                                      Option.map((child) => detached.kill(child, 'SIGTERM').pipe(Effect.andThen(detached.release(child)))),
                                      Effect.transposeOption,
                                  );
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
                    return yield* Option.match(yield* runner(Option.fromUndefinedOr(e.agentId)), {
                        onNone: Effect.fnUntraced(function* () {
                            const [{ command, refused }, prompt] = yield* Effect.all([read(input.command, Option.fromUndefinedOr(e.agentId)), encodePrompt(input)]);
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
                                const ending = yield* Effect.raceAll([
                                    detached.wait(child).pipe(
                                        Effect.map(Detached.Ending.$match({ Exited: ({ code, end }) => Ending.Exited({ code, end }), Lost: () => Ending.Failed({ reason: 'the run ended with no exit status' }) })),
                                        Effect.orElseSucceed(() => Ending.Cut()),
                                    ),
                                    DateTime.now.pipe(
                                        Effect.flatMap((now) => input.limit.pipe(Duration.subtract(DateTime.distance(start, now)), Duration.max(Duration.zero), Effect.sleep)),
                                        Effect.as(Ending.Limit()),
                                    ),
                                    Stream.fromEffectSchedule(sample(child.supervisor), Schedule.spaced(QUIET.every)).pipe(
                                        Stream.sliding(Math.round(Duration.toMillis(QUIET.after) / Duration.toMillis(QUIET.every)) + 1),
                                        Stream.filter((window) => window.every((each) => Equal.equals(each, Array.headNonEmpty(window)))),
                                        Stream.runHead,
                                        Effect.flatMap(Effect.fromOption),
                                        Effect.map((window) => Ending.Quiet({ sample: Array.lastNonEmpty(window) })),
                                    ),
                                ]);
                                const report = (state: string, lines: readonly string[], end: DateTime.Utc): ToolCallResult => ({
                                    result: [`${command.model.pipe(Option.match({ onNone: () => command.label, onSome: (model) => `${command.label} on ${model}` }))} ${state} after ${start.pipe(DateTime.distance(end), Duration.format)}`, ...lines].join('\n'),
                                });
                                const ended = (state: string, lines: readonly string[]) =>
                                    detached.kill(child, 'SIGTERM').pipe(
                                        Effect.andThen(DateTime.now),
                                        Effect.map((end) => report(state, lines, end)),
                                    );
                                return yield* Ending.$match(ending, {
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
                                    Failed: ({ reason }) => Effect.map(DateTime.now, (end) => report('failed', [`failure: ${reason}`], end)),
                                    Limit: () => ended('ended at its limit', []),
                                    Quiet: ({ sample: { processes, cpu, write } }) =>
                                        ended('ended quiet', [
                                            `${FORMAT.count(processes.length, { one: 'process', other: 'processes' })} held unchanged at ${Duration.format(cpu)} of cpu time over ${Duration.format(QUIET.after)}`,
                                            ...Option.toArray(write).map(({ path: file, modified }) => `last write to ${file} at ${DateTime.formatIso(modified)}`),
                                        ]),
                                    Cut: () => Effect.succeed<ToolCallResult>({ deny: `${command.label} runs on as pid ${child.pid}: this plugin copy stopped watching it, and the next one takes it over` }),
                                });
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
