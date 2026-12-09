import { mount } from '@rasm/claude-harness/mount';
import { Engine } from '@rasm/claude-harness/session/engine';
import { run } from '@rasm/process/child/run';
import type { On } from 'claude-code';
import { Array, Context, Duration, Effect, FileSystem, Layer, Match, Option, Path, Record, Ref, Semaphore, Struct } from 'effect';
import { KeyValueStore } from 'effect/persistence';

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
    make: Effect.all({ root: Ref.make(Option.none<string>()), lock: Semaphore.make(1), skills: Effect.map(KeyValueStore.KeyValueStore, (store) => KeyValueStore.prefix(store, 'skill:')) }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const real = (file: string) => FileSystem.FileSystem.use((fs) => fs.realPath(file)).pipe(Effect.orElseSucceed(() => file));
const queued = <A, E, R>(effect: Effect.Effect<A, E, R>) => Effect.flatMap(Memories, ({ lock }) => Semaphore.withPermit(lock)(effect));
const regenerate = Effect.fnUntraced(function* (root: string) {
    const [engine, path] = yield* Effect.all([Engine, Path.Path]);
    const { failed, stdout } = yield* run(['uv', 'run', '--locked', '--script', path.join(engine.plugin.root, 'skills', 'memory', 'scripts', 'index.py'), root], { env: { CLAUDE_CODE_SESSION_ID: yield* engine.id }, within: Duration.minutes(2) }).pipe(
        Effect.map((ok) => ({ ...ok, failed: false })),
        Effect.catchTag('ExitError', (exited) => Effect.succeed({ ...exited, failed: true })),
    );
    return { failed, report: stdout.trim() };
}, queued);
const refresh = (root: string) => Effect.tap(regenerate(root), () => Engine.use((engine) => engine.invalidate('prompt.context')));

// --- [COMPOSITION] ---------------------------------------------------------------------

function register(on: On) {
    mount(on, {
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
                                const path = yield* Path.Path;
                                const root = path.dirname(yield* real(file.path));
                                yield* Memories.use(({ root: held }) => Ref.set(held, Option.some(root)));
                                const [{ failed, report }, content] = yield* Effect.all([regenerate(root), FileSystem.FileSystem.use((fs) => fs.readFileString(file.path))]);
                                return { blocks: failed ? [...answer.blocks, { name: 'memoryIndex', text: report }] : answer.blocks, instructionFiles: files.map((row) => (row === file ? { ...row, content } : row)) };
                            }),
                        },
                    );
                }),
            'prompt.attachment': (e, next) =>
                Effect.flatMap(next(e), (answer) =>
                    Option.fromNullOr(answer.text).pipe(
                        Option.filter(() => e.type === 'invoked_skills'),
                        Option.match({
                            onNone: () => Effect.succeed(answer),
                            onSome: Effect.fnUntraced(function* (text) {
                                const { skills } = yield* Memories;
                                const saved = yield* Effect.all(
                                    Record.fromIterableWith(text.matchAll(CUT), ({ groups: { name = '' } = {} }) => [name, skills.get(name).pipe(Effect.catch((error) => Effect.as(Effect.logWarning('skill text unread, cut text kept', error).pipe(Effect.annotateLogs({ skill: name })), undefined)))]),
                                );
                                return {
                                    ...answer,
                                    text: text.replaceAll(
                                        CUT,
                                        (_, head: string, name: string, prefix: string) =>
                                            `${head}${Option.fromUndefinedOr(saved[name]).pipe(
                                                Option.filter((full) => full.length > prefix.length && full.startsWith(prefix)),
                                                Option.getOrElse(() => `${prefix}${MARKER}`),
                                            )}`,
                                    ),
                                };
                            }),
                        }),
                    ),
                ),
            'skill.prompt': (e, next) => Effect.tap(next(e), ({ text }) => Memories.use(({ skills }) => skills.set(e.skill, text)).pipe(Effect.catchCause((cause) => Effect.logWarning('skill text unrecorded', cause).pipe(Effect.annotateLogs({ skill: e.skill }))))),
            'tool.call': (e, next) =>
                Match.value(e).pipe(
                    Match.when({ tool: Match.is('Write', 'Edit') }, ({ file_path }) =>
                        Effect.gen(function* () {
                            const [path, target, under] = yield* Effect.all([Path.Path, real(file_path), Memories.use(({ root }) => Ref.get(root))]);
                            const folder = Option.filter(under, (held) => target.endsWith('.md') && Option.isSome(path.resolveWithin(held, path.relative(held, path.resolve(target)))));
                            const answer = yield* Option.exists(folder, (held) => path.resolve(target) === path.join(held, INDEX)) ? Effect.succeed({ deny: `${INDEX}: generated from each memory file's description on every write, edit that description` }) : next(e);
                            const indexed = yield* folder.pipe(
                                Option.filter(() => answer.deny === undefined),
                                Option.map(refresh),
                                Effect.transposeOption,
                            );
                            return answer.deny === undefined ? { ...answer, context: [...(answer.context ?? []), ...indexed.pipe(Option.map(Struct.get('report')), Option.toArray)] } : answer;
                        }),
                    ),
                    Match.orElse(next),
                ),
            'turn.complete': Effect.fnUntraced(function* (e, next) {
                const answer = yield* next(e);
                const [{ root }, engine] = yield* Effect.all([Memories, Engine]);
                yield* (yield* Ref.get(root)).pipe(
                    Option.map((folder) =>
                        run(['git', '-C', folder, 'status', '--porcelain']).pipe(
                            Effect.map(({ stdout }) => stdout.trim() !== ''),
                            Effect.catchTag('ExitError', () => Effect.succeed(true)),
                            queued,
                            Effect.flatMap((dirty) =>
                                refresh(folder).pipe(
                                    Effect.flatMap(({ report }) => engine.deliver(Engine.Delivery.Note({ text: report, agent: Option.none() }))),
                                    Effect.when(Effect.succeed(dirty)),
                                ),
                            ),
                        ),
                    ),
                    Effect.transposeOption,
                );
                return answer;
            }),
        },
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
