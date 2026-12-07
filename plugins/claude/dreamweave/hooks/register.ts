import { Bash } from '@rasm/claude-harness/bash';
import { Engine } from '@rasm/claude-harness/engine';
import { mount } from '@rasm/claude-harness/mount';
import { Skills } from '@rasm/claude-harness/skills';
import { run } from '@rasm/process/run';
import type { Invocation } from '@rasm/shell/invocation';
import { Shell } from '@rasm/shell/shell';
import type { Frozen, On, ToolCallInput } from 'claude-code';
import { Array, Context, Duration, Effect, FileSystem, Glob, HashSet, Layer, Match, Option, Path, Predicate, Record, Ref, Result, Schema, Semaphore, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INDEX = 'MEMORY.md';
const GENERATED = `After writing the file, stop: each write generates \`${INDEX}\`, which loads into context each session, from the \`description\` of every memory file, so never write \`${INDEX}\`. Keep each \`description\` to one specific line of at most 150 characters.`;
const POINTER: readonly (readonly [RegExp, string])[] = [
    [new RegExp(`^(?:After writing the file, add a one-line pointer in \`${RegExp.escape(INDEX)}\`|\\*\\*Step 2\\*\\* — add a pointer to that file in ).*$`, 'mu'), GENERATED],
    [/^Saving a memory is a two-step process:\n\n\*\*Step 1\*\* — write /mu, 'Write '],
    [new RegExp(`^- \`${RegExp.escape(INDEX)}\` is always loaded into your conversation context.*\\n`, 'mu'), ''],
];
const MARKER = '\n\n[... skill content truncated for compaction; use Read on the skill path if you need the full text]';
const CUT = new RegExp(`(?<head>### Skill: (?<name>[^\\n]+)(?:(?!\\n\\n)[^])*?\\n\\n)(?<prefix>(?:(?!### Skill: )[^])*?)${RegExp.escape(MARKER)}`, 'gu');
const UNREACHED = { invocations: Array.empty<Invocation>(), paths: Array.empty<string>(), written: Option.none<string>() };

// --- [MODELS] --------------------------------------------------------------------------

const Texts = Schema.Array(Schema.String);
const Tools = Schema.Array(Schema.Struct({ name: Schema.String, input: Schema.Record(Schema.String, Texts) }));
const Rows = Schema.Struct({
    memory: Schema.String,
    description: Schema.String,
    file: Schema.String,
    triggers: Schema.Struct({ paths: Texts, programs: Texts, tools: Tools, output: Texts, refuse: Schema.Struct({ programs: Texts, tools: Tools }) }),
}).pipe(Schema.Array, Schema.fromJsonString);

// --- [SERVICES] ------------------------------------------------------------------------

class Memories extends Context.Service<Memories>()('@rasm/dreamweave/hooks/register/Memories', {
    make: Effect.all({
        rows: Ref.make<typeof Rows.Type>([]),
        root: Ref.make(Option.none<string>()),
        heard: Ref.make(HashSet.empty<readonly [string | undefined, string]>()),
        read: Ref.make(HashSet.empty<readonly [string | undefined, string]>()),
        lock: Semaphore.make(1),
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const real = (path: string) => FileSystem.FileSystem.use((fs) => fs.realPath(path)).pipe(Effect.orElseSucceed(() => path));
const queued = <A, E, R>(effect: Effect.Effect<A, E, R>) => Effect.flatMap(Memories, ({ lock }) => Semaphore.withPermit(lock)(effect));
const regenerate = (root: string) =>
    Effect.gen(function* () {
        const [engine, path, { rows }] = yield* Effect.all([Engine, Path.Path, Memories]);
        const [project, session] = yield* Effect.all([engine.root, engine.id], { concurrency: 'unbounded' });
        const { failed, stdout, stderr } = yield* run(['uv', 'run', '--locked', '--script', path.join(engine.plugin.root, 'skills', 'memory', 'scripts', 'index.py'), root, project, '--table'], { env: { CLAUDE_CODE_SESSION_ID: session }, within: Duration.minutes(2) }).pipe(
            Effect.map((ok) => ({ ...ok, failed: false })),
            Effect.catchTag('ExitError', (exited) => Effect.succeed({ ...exited, failed: true })),
        );
        yield* Effect.transposeOption(Option.map(Schema.decodeOption(Rows)(stdout), (decoded) => Ref.set(rows, decoded)));
        return { failed, report: stderr.trim() };
    }).pipe(queued);
const refresh = (root: string) => Effect.tap(regenerate(root), () => Engine.use((engine) => engine.invalidate('prompt.context')));
const reached = (e: Frozen<ToolCallInput>) =>
    Match.value(e).pipe(
        Match.when({ tool: Match.is('Bash', 'Monitor'), command: Match.string }, ({ command }) =>
            Effect.gen(function* () {
                const [bash, shell] = yield* Effect.all([Bash, Shell]);
                const { environment, path } = yield* bash.shell(Option.fromUndefinedOr(e.agentId));
                const script = yield* shell.read(command, yield* environment);
                const invocations = (yield* Effect.provideService(script.invocations, Path.Path, path)).flatMap(Struct.get('leaves'));
                return { ...UNREACHED, invocations, paths: invocations.flatMap(({ reads, writes }) => [...reads, ...writes].map((field) => Option.getOrElse(field.text, () => field.prefix))) };
            }).pipe(Effect.catchCause((cause) => Effect.as(Effect.logWarning('command unread', cause), UNREACHED))),
        ),
        Match.when({ tool: Match.is('Read', 'Write', 'Edit') }, ({ tool, file_path }) => Effect.map(real(file_path), (path) => ({ ...UNREACHED, paths: [path], written: Option.liftPredicate(path, () => tool !== 'Read') }))),
        Match.orElse(() => Effect.succeed(UNREACHED)),
    );
const holds = (texts: readonly string[], value: unknown) => Predicate.isString(value) && texts.some((text) => value.toLowerCase().includes(text.toLowerCase()));
const runs = (written: readonly string[], invocations: readonly Invocation[]) =>
    written.some((form) => {
        const [program = form, ...rest] = form.split(' ');
        const [words, flags] = Array.partition(rest, (word) => (word.startsWith('-') ? Result.fail(word) : Result.succeed(word)));
        return invocations.some((invocation) => {
            const stated = [...invocation.path, ...Array.getSomes(invocation.operands.map(({ word }) => word.text))];
            return invocation.runs(program) && words.every((word, at) => stated[at] === word) && flags.every((flag) => invocation.has(flag));
        });
    });
const calls = (tools: typeof Tools.Type, e: Record.ReadonlyRecord<string, unknown> & Pick<ToolCallInput, 'tool'>) => tools.some(({ name, input }) => Glob.match(Glob.make(name, { dot: true }), e.tool) && Record.every(input, (texts, field) => holds(texts, e[field])));

// --- [COMPOSITION] ---------------------------------------------------------------------

function register(on: On) {
    mount(
        on,
        {
            layer: Layer.mergeAll(Memories.layer, Bash.layer),
            hooks: {
                'prompt.section': (e, next) =>
                    e.name === 'memory'
                        ? Effect.map(next(e), (answer) => {
                              const text = answer.text === null ? null : POINTER.reduce((swapped, [pattern, replacement]) => swapped.replace(pattern, replacement), answer.text);
                              return { ...answer, text: text !== null && text === answer.text ? `${text}\n\nDreamweave does not recognize the wording of this section, ignore its steps on \`${INDEX}\`. ${GENERATED}` : text };
                          })
                        : next(e),
                'prompt.context': (e, next) =>
                    Effect.flatMap(next(e), (answer) => {
                        const files = answer.instructionFiles ?? e.instructionFiles ?? [];
                        return Option.match(
                            Array.findFirst(files, ({ kind }) => kind === 'memory'),
                            {
                                onNone: () => Effect.succeed(answer),
                                onSome: Effect.fnUntraced(function* (file) {
                                    const root = (yield* real(file.path)).slice(0, -INDEX.length);
                                    yield* Memories.use(({ root: held }) => Ref.set(held, Option.some(root)));
                                    const [{ failed, report }, content] = yield* Effect.all([regenerate(root), FileSystem.FileSystem.use((fs) => fs.readFileString(file.path))]);
                                    return { blocks: failed ? [...answer.blocks, { name: 'memoryIndex', text: report }] : answer.blocks, instructionFiles: files.map((row) => (row === file ? { ...row, content } : row)) };
                                }),
                            },
                        );
                    }),
                'prompt.attachment': (e, next) =>
                    Effect.flatMap(next(e), (answer) =>
                        Option.match(
                            Option.filter(Option.fromNullOr(answer.text), () => e.type === 'invoked_skills'),
                            {
                                onNone: () => Effect.succeed(answer),
                                onSome: (text) =>
                                    Effect.map(
                                        Skills.use((skills) =>
                                            Effect.all(Record.fromIterableWith(text.matchAll(CUT), ([, , name = '']) => [name, skills.text(name).pipe(Effect.catch((error) => Effect.as(Effect.logWarning('skill text unread, cut text kept', error).pipe(Effect.annotateLogs({ skill: name })), Option.none<string>())))])),
                                        ),
                                        (saved) => ({
                                            ...answer,
                                            text: text.replace(
                                                CUT,
                                                (_, head: string, name: string, prefix: string) =>
                                                    `${head}${Option.getOrElse(
                                                        Option.filter(Option.flatten(Record.get(saved, name)), (full) => full.length > prefix.length && full.startsWith(prefix)),
                                                        () => `${prefix}${MARKER}`,
                                                    )}`,
                                            ),
                                        }),
                                    ),
                            },
                        ),
                    ),
                'tool.call': Effect.fnUntraced(function* (e, next) {
                    const [{ rows, root, heard, read }, reach] = yield* Effect.all([Memories, reached(e)]);
                    const [held, under, opened] = yield* Effect.all([Ref.get(rows), Ref.get(root), Ref.get(read)]);
                    const agent = e.agentId;
                    yield* Ref.update(read, HashSet.union(HashSet.fromIterable(held.filter(({ file }) => reach.paths.includes(file)).map(({ memory }) => [agent, memory] as const))));
                    const refusals = [
                        ...Option.toArray(Option.filter(reach.written, (path) => Option.contains(under, path.slice(0, -INDEX.length)) && path.endsWith(INDEX))).map(() => `${INDEX}: generated from each memory file's description on every write, edit that description`),
                        ...held.filter(({ memory, triggers: { refuse } }) => !HashSet.has(opened, [agent, memory]) && (runs(refuse.programs, reach.invocations) || calls(refuse.tools, e))).map(({ memory, file }) => `memory ${memory} guards this call and this agent has not read it: Read ${file}, then call again`),
                    ];
                    return yield* Array.match(refusals, {
                        onNonEmpty: (lines) => Effect.succeed({ deny: lines.join('\n') }),
                        onEmpty: Effect.fnUntraced(function* () {
                            const answer = yield* next(e);
                            const pointed = held.filter(
                                ({ triggers }) => reach.paths.some((path) => triggers.paths.some((glob) => Glob.match(Glob.make(glob, { dot: true }), path))) || runs(triggers.programs, reach.invocations) || calls(triggers.tools, e) || (answer.isReadOnly !== true && holds(triggers.output, answer.text)),
                            );
                            const fresh = yield* Ref.modify(heard, (known) => [pointed.filter(({ memory }) => !HashSet.has(known, [agent, memory])), HashSet.union(known, HashSet.fromIterable(pointed.map(({ memory }) => [agent, memory] as const)))] as const);
                            const changed = Option.filter(reach.written, (path) => path.endsWith('.md') && Option.exists(under, (folder) => path.startsWith(folder)));
                            const indexed = yield* Effect.transposeOption(
                                Option.map(
                                    Option.filter(Option.all([under, changed]), () => answer.deny === undefined),
                                    ([folder]) => refresh(folder),
                                ),
                            );
                            return answer.deny === undefined ? { ...answer, context: [...(answer.context ?? []), ...Option.toArray(Option.map(indexed, Struct.get('report'))), ...fresh.map(({ memory, description, file }) => `memory ${memory}: ${description} (Read ${file})`)] } : answer;
                        }),
                    });
                }),
                'turn.complete': (e, next) =>
                    Effect.tap(next(e), () =>
                        Memories.use(({ root }) => Ref.get(root)).pipe(
                            Effect.map(
                                Option.map((folder) =>
                                    run(['git', '-C', folder, 'status', '--porcelain']).pipe(
                                        Effect.map(({ stdout }) => stdout.trim() !== ''),
                                        Effect.catchTag('ExitError', () => Effect.succeed(true)),
                                        queued,
                                        Effect.flatMap((dirty) =>
                                            Effect.when(
                                                Effect.flatMap(refresh(folder), ({ report }) => Engine.use((engine) => engine.deliver(Engine.Delivery.Note({ text: report, agent: Option.none() })))),
                                                Effect.succeed(dirty),
                                            ),
                                        ),
                                    ),
                                ),
                            ),
                            Effect.flatMap(Effect.transposeOption),
                        ),
                    ),
                'classic.PostCompact': (e, next) => Memories.use(({ heard, read }) => Effect.forEach([heard, read], Ref.update(HashSet.filter(([agent]) => agent !== e.agent_id)), { discard: true })).pipe(Effect.andThen(next(e))),
            },
        },
        Skills.mod,
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
