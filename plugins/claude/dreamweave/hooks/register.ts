import { Engine } from '@rasm/claude-harness/engine';
import { mount } from '@rasm/claude-harness/mount';
import { Skills } from '@rasm/claude-harness/skills';
import { run } from '@rasm/process/run';
import type { On } from 'claude-code';
import { Array, Context, Duration, Effect, FileSystem, Layer, Match, Option, Path, Record, Ref, Semaphore, Struct } from 'effect';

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

// --- [SERVICES] ------------------------------------------------------------------------

class Memories extends Context.Service<Memories>()('@rasm/dreamweave/hooks/register/Memories', {
    make: Effect.all({ root: Ref.make(Option.none<string>()), lock: Semaphore.make(1) }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const real = (path: string) => FileSystem.FileSystem.use((fs) => fs.realPath(path)).pipe(Effect.orElseSucceed(() => path));
const queued = <A, E, R>(effect: Effect.Effect<A, E, R>) => Effect.flatMap(Memories, ({ lock }) => Semaphore.withPermit(lock)(effect));
const regenerate = (root: string) =>
    Effect.gen(function* () {
        const [engine, path] = yield* Effect.all([Engine, Path.Path]);
        const { failed, stdout } = yield* run(['uv', 'run', '--locked', '--script', path.join(engine.plugin.root, 'skills', 'memory', 'scripts', 'index.py'), root], { env: { CLAUDE_CODE_SESSION_ID: yield* engine.id }, within: Duration.minutes(2) }).pipe(
            Effect.map((ok) => ({ ...ok, failed: false })),
            Effect.catchTag('ExitError', (exited) => Effect.succeed({ ...exited, failed: true })),
        );
        return { failed, report: stdout.trim() };
    }).pipe(queued);
const refresh = (root: string) => Effect.tap(regenerate(root), () => Engine.use((engine) => engine.invalidate('prompt.context')));

// --- [COMPOSITION] ---------------------------------------------------------------------

function register(on: On) {
    mount(
        on,
        {
            layer: Memories.layer,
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
                'tool.call': (e, next) =>
                    Match.value(e).pipe(
                        Match.when({ tool: Match.is('Write', 'Edit') }, ({ file_path }) =>
                            Effect.gen(function* () {
                                const [path, under] = yield* Effect.all([real(file_path), Memories.use(({ root }) => Ref.get(root))]);
                                const folder = Option.filter(under, (held) => path.startsWith(held) && path.endsWith('.md'));
                                const answer = yield* Option.exists(folder, (held) => path === `${held}${INDEX}`) ? Effect.succeed({ deny: `${INDEX}: generated from each memory file's description on every write, edit that description` }) : next(e);
                                const indexed = yield* Effect.transposeOption(
                                    Option.map(
                                        Option.filter(folder, () => answer.deny === undefined),
                                        refresh,
                                    ),
                                );
                                return answer.deny === undefined ? { ...answer, context: [...(answer.context ?? []), ...Option.toArray(Option.map(indexed, Struct.get('report')))] } : answer;
                            }),
                        ),
                        Match.orElse(next),
                    ),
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
            },
        },
        Skills.mod,
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
