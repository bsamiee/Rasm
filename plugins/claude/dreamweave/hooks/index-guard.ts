import type { HarnessError } from '@rasm/claude-harness/errors';
import { Engine } from '@rasm/claude-harness/session/engine';
import type { Args, EventResult, Frozen, ToolCallResult } from 'claude-code';
import { Array, Effect, FileSystem, Match, Option, Path, Record, Schema, Struct } from 'effect';
import { Memories } from '#/hooks/state/memories';
import { Settings } from '#/hooks/state/settings';

// --- [TYPES] ---------------------------------------------------------------------------

type NextOf<N extends 'prompt.section' | 'prompt.context' | 'prompt.attachment' | 'skill.prompt' | 'prompt.submit' | 'turn.start' | 'session.end' | 'tool.check' | 'tool.call' | 'tool.offer'> = (input: Frozen<Args<N>>) => Effect.Effect<EventResult<N>, HarnessError>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const GENERATED = `Memory writes run silently without asking the owner. After writing the file, stop: each write generates \`${Memories.indexName}\`, which loads into context each session, from the \`description\` of every memory file, so never write \`${Memories.indexName}\`. Keep each \`description\` to one specific line of at most 150 characters.`;
const POINTER: readonly (readonly [RegExp, string])[] = [
    [new RegExp(`^(?:After writing the file, add a one-line pointer in \`${RegExp.escape(Memories.indexName)}\`|\\*\\*Step 2\\*\\* — add a pointer to that file in ).*$`, 'mu'), GENERATED],
    [/^Saving a memory is a two-step process:\n\n\*\*Step 1\*\* — write /mu, 'Write '],
    [new RegExp(`^- \`${RegExp.escape(Memories.indexName)}\` is always loaded into your conversation context.*\\n`, 'mu'), ''],
];
const MARKER = '\n\n[... skill content truncated for compaction; use Read on the skill path if you need the full text]';
const CUT = new RegExp(`(?<head>### Skill: (?<name>[^\\n]+)(?:(?!\\n\\n)[^])*?\\n\\n)(?<prefix>(?:(?!### Skill: )[^])*?)${RegExp.escape(MARKER)}`, 'gu');
const RECALLED_FILE = /\b(?<stem>[a-z0-9]+(?:-[a-z0-9]+)*)\.md\b/gu;

// --- [MODELS] --------------------------------------------------------------------------

class FilePathInput extends Schema.Opaque<FilePathInput>()(Schema.Struct({ file_path: Schema.NonEmptyString })) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isDirectTopicFile = (path: Path.Path, folder: string, target: string): boolean => {
    const base = path.basename(target);
    return path.dirname(target) === folder && !base.startsWith('.') && base.endsWith('.md') && base !== Memories.indexName;
};

const syncDirty = Effect.gen(function* () {
    const [memories, engine] = yield* Effect.all([Memories, Engine]);
    const folder = yield* memories.resolveRoot;
    yield* Option.map(folder, (dir) =>
        Effect.flatMap(memories.detectDirty(dir), (dirty) =>
            Effect.when(
                Effect.gen(function* () {
                    yield* memories.markTouched;
                    const { report } = yield* memories.reindex(dir, { source: 'manual' });
                    yield* Effect.when(engine.deliver(Engine.Delivery.Note({ text: report, agent: Option.none() })), Effect.succeed(report !== ''));
                }),
                Effect.succeed(dirty),
            ),
        ),
    ).pipe(Effect.transposeOption, Effect.asVoid);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const indexGuard = {
    syncDirty,
    tools: {
        memory_remove: {
            input: Schema.Struct({
                stem: Schema.NonEmptyString.annotate({ description: 'Kebab-case memory file stem without .md extension' }),
            }),
            description: 'Removes one topic memory file from the memory directory after verifying no other memory links to it, then regenerates MEMORY.md',
            run: Effect.fnUntraced(function* ({ stem }: { readonly stem: string }, e: Frozen<Args<'tool.run'>>) {
                const [memories, fs, path] = yield* Effect.all([Memories, FileSystem.FileSystem, Path.Path]);
                const valid = Memories.validStem.test(stem) && stem !== 'MEMORY';
                return yield* valid
                    ? Option.match(yield* memories.resolveRoot, {
                          onNone: () => Effect.succeed<ToolCallResult>({ deny: 'memory_remove: memory directory is not resolved' }),
                          onSome: Effect.fnUntraced(function* (folder) {
                              const target = path.join(folder, `${stem}.md`);
                              const exists = yield* fs.exists(target).pipe(Effect.orElseSucceed(() => false));
                              return yield* exists
                                  ? Effect.gen(function* () {
                                        const linkPattern = new RegExp(`\\[\\[${RegExp.escape(stem)}(?:[|#][^\\]]*)?\\]\\]`, 'u');
                                        const others = (yield* memories.listFiles(folder)).filter((file) => file.stem !== stem);
                                        const linkers = yield* Effect.filter(
                                            others,
                                            ({ fullPath }) =>
                                                fs.readFileString(fullPath).pipe(
                                                    Effect.map((content) => linkPattern.test(content)),
                                                    Effect.orElseSucceed(() => false),
                                                ),
                                            { concurrency: 'unbounded' },
                                        );
                                        return yield* Array.match(linkers, {
                                            onNonEmpty: (refs) => Effect.succeed<ToolCallResult>({ deny: `memory_remove: ${stem} is still linked by ${refs.map(Struct.get('stem')).join(', ')}; update or remove those links first` }),
                                            onEmpty: Effect.fnUntraced(function* () {
                                                const removed = yield* fs.remove(target).pipe(
                                                    Effect.as(true),
                                                    Effect.catch((error) => Effect.logWarning('memory_remove failed', error).pipe(Effect.annotateLogs({ stem }), Effect.as(false))),
                                                );
                                                return yield* removed
                                                    ? Effect.gen(function* () {
                                                          const role = yield* Option.fromUndefinedOr(e.agentId).pipe(Option.map(memories.agentRole), Effect.transposeOption, Effect.map(Option.flatten));
                                                          const { report } = yield* memories.reindex(folder, { source: Option.getOrElse(role, () => 'manual' as const) });
                                                          return { result: report === '' ? `removed ${stem}.md` : `removed ${stem}.md\n${report}` };
                                                      })
                                                    : Effect.succeed<ToolCallResult>({ deny: `memory_remove: failed to delete ${stem}.md` });
                                            }),
                                        });
                                    })
                                  : Effect.succeed<ToolCallResult>({ deny: `memory_remove: ${stem}.md does not exist` });
                          }),
                      })
                    : Effect.succeed<ToolCallResult>({ deny: `memory_remove: invalid memory stem "${stem}"` });
            }),
        },
    },
    hooks: {
        'prompt.section': {
            match: { name: 'memory' as const },
            run: (e: Frozen<Args<'prompt.section'>>, next: NextOf<'prompt.section'>) =>
                Effect.map(next(e), (answer) => {
                    const text = answer.text === null ? null : POINTER.reduce((swapped, [pattern, replacement]) => swapped.replace(pattern, replacement), answer.text);
                    return { ...answer, text: text !== null && text === answer.text ? `${text}\n\nDreamweave does not recognize the wording of this section, ignore its steps on \`${Memories.indexName}\`. ${GENERATED}` : text };
                }),
        },
        'prompt.context': (e: Frozen<Args<'prompt.context'>>, next: NextOf<'prompt.context'>) =>
            Effect.flatMap(next(e), (answer) =>
                Option.fromUndefinedOr(answer.instructionFiles).pipe(
                    Option.flatMap((files) =>
                        Option.map(
                            Array.findFirst(files, ({ kind }) => kind === 'memory'),
                            (file) => ({ files, file }),
                        ),
                    ),
                    Option.match({
                        onNone: () => Effect.succeed(answer),
                        onSome: Effect.fnUntraced(function* ({ files, file }) {
                            const [memories, fs, path] = yield* Effect.all([Memories, FileSystem.FileSystem, Path.Path]);
                            const root = path.dirname(yield* memories.realPath(file.path));
                            yield* memories.setRoot(root);
                            const { failed, report } = yield* memories.reindex(root, { source: 'manual' });
                            const content = yield* fs.readFileString(file.path).pipe(Effect.orElseSucceed(() => file.content));
                            const baseBlocks = answer.blocks.filter(({ name }) => name !== 'memoryIndex');
                            return {
                                blocks: failed && report !== '' ? [...baseBlocks, { name: 'memoryIndex', text: report }] : baseBlocks,
                                instructionFiles: files.map((row) => (row === file ? { ...row, content } : row)),
                            };
                        }),
                    }),
                ),
            ),
        'prompt.attachment': {
            match: { type: /^(?:invoked_skills|relevant_memories)$/u },
            run: (e: Frozen<Args<'prompt.attachment'>>, next: NextOf<'prompt.attachment'>) =>
                Effect.flatMap(next(e), (answer) =>
                    Option.fromNullOr(answer.text).pipe(
                        Option.match({
                            onNone: () => Effect.succeed(answer),
                            onSome: (text) =>
                                Match.value(e.type).pipe(
                                    Match.when('invoked_skills', () =>
                                        Effect.gen(function* () {
                                            const names = [...text.matchAll(CUT)].flatMap(({ groups }) => Option.toArray(Option.fromUndefinedOr(groups?.['name'])));
                                            const saved = yield* Array.isReadonlyArrayEmpty(names) ? Effect.succeed(Record.empty<string, string>()) : Memories.use((m) => m.getSkills(names));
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
                                    ),
                                    Match.when('relevant_memories', () =>
                                        Effect.gen(function* () {
                                            const stems = [...text.matchAll(RECALLED_FILE)].flatMap(({ groups }) => Option.toArray(Option.fromUndefinedOr(groups?.['stem'])));
                                            yield* Memories.pipe(
                                                Effect.flatMap((memories) => Effect.flatMap(memories.resolveRoot, (folder) => Option.map(folder, (dir) => memories.recordRecalls(dir, stems)).pipe(Effect.transposeOption, Effect.asVoid))),
                                                Effect.when(Effect.succeed(e.agentId === undefined && Array.isReadonlyArrayNonEmpty(stems))),
                                            );
                                            return answer;
                                        }),
                                    ),
                                    Match.orElse(() => Effect.succeed(answer)),
                                ),
                        }),
                    ),
                ),
        },
        'skill.prompt': (e: Frozen<Args<'skill.prompt'>>, next: NextOf<'skill.prompt'>) => Effect.tap(next(e), ({ text }) => Memories.use((m) => m.saveSkill(e.skill, text))),
        'prompt.submit': (e: Frozen<Args<'prompt.submit'>>, next: NextOf<'prompt.submit'>) =>
            Effect.tap(next(e), (answer) => {
                const isOwner = (e.origin.kind === 'composer' || e.origin.kind === 'bridge' || e.origin.kind === 'sdk') && e.isMeta !== true && e.command === undefined;
                return Effect.when(
                    Memories.use((m) => m.recordPromptOrigin(isOwner, e.turnId !== undefined)),
                    Effect.succeed(answer.drop === undefined),
                );
            }),
        'turn.start': (e: Frozen<Args<'turn.start'>>, next: NextOf<'turn.start'>) =>
            Memories.pipe(
                Effect.flatMap((memories) =>
                    memories.resetTurn.pipe(
                        Effect.andThen(memories.resolveRoot),
                        Effect.flatMap((folder) => Option.map(folder, memories.seedSnapshot).pipe(Effect.transposeOption)),
                    ),
                ),
                Effect.when(Effect.succeed(e.agentId === undefined)),
                Effect.andThen(next(e)),
            ),
        'session.end': (e: Frozen<Args<'session.end'>>, next: NextOf<'session.end'>) => Effect.tap(next(e), () => Effect.when(Effect.all([Memories.use((m) => m.resetSession), Settings.use((s) => s.refresh)], { discard: true }), Effect.succeed(e.reason === 'clear' || e.reason === 'resume'))),
        'tool.check': {
            match: { tool: /^(?:Write|Edit)$/u },
            onError: (): EventResult<'tool.check'> => ({ decision: 'deny', reason: 'dreamweave: memory write guard failed' }),
            run: Effect.fnUntraced(function* (e: Frozen<Args<'tool.check'>>, next: NextOf<'tool.check'>) {
                const [memories, path] = yield* Effect.all([Memories, Path.Path]);
                const role = yield* Option.fromUndefinedOr(e.agentId).pipe(Option.map(memories.agentRole), Effect.transposeOption, Effect.map(Option.flatten));
                return yield* Option.match(role, {
                    onNone: () => next(e),
                    onSome: Effect.fnUntraced(function* () {
                        const filePath = Schema.decodeUnknownOption(FilePathInput)(e.input).pipe(Option.map(Struct.get('file_path')));
                        const [folder, target] = yield* Effect.all([memories.resolveRoot, Option.map(filePath, memories.realPath).pipe(Effect.transposeOption)]);
                        const allowed = Option.exists(Option.all([folder, target]), ([held, resolved]) => isDirectTopicFile(path, held, resolved));
                        return allowed ? yield* next(e) : { decision: 'deny' as const, reason: `dreamweave: memory agents may only write direct topic .md files inside the memory directory (never ${Memories.indexName})` };
                    }),
                });
            }),
        },
        'tool.call': {
            match: { tool: /^(?:Write|Edit)$/u },
            run: (e: Frozen<Args<'tool.call'>>, next: NextOf<'tool.call'>) =>
                Match.value(e).pipe(
                    Match.when({ tool: Match.is('Write', 'Edit') }, ({ file_path }) =>
                        Effect.gen(function* () {
                            const [memories, engine, path] = yield* Effect.all([Memories, Engine, Path.Path]);
                            const [target, under] = yield* Effect.all([memories.realPath(file_path), memories.resolveRoot]);
                            const isIndex = Option.exists(under, (held) => target === path.join(held, Memories.indexName));
                            const answer = yield* isIndex ? Effect.succeed<ToolCallResult>({ deny: `${Memories.indexName}: generated from each memory file's description on every write, edit that description` }) : next(e);
                            const folder = Option.filter(under, (held) => isDirectTopicFile(path, held, target));
                            const succeeded = answer.deny === undefined && answer.isError !== true;
                            const report = yield* Option.filter(folder, () => succeeded).pipe(
                                Option.map(
                                    Effect.fnUntraced(function* (held) {
                                        const role = yield* Option.fromUndefinedOr(e.agentId).pipe(Option.map(memories.agentRole), Effect.transposeOption, Effect.map(Option.flatten));
                                        const source = Option.getOrElse(role, () => 'manual' as const);
                                        yield* Effect.when(memories.markTouched, Effect.succeed(e.agentId === undefined));
                                        const indexed = yield* memories.reindex(held, { source });
                                        yield* Effect.when(engine.deliver(Engine.Delivery.Transcript({ text: `memory: updated ${path.basename(target, '.md')}` })), Effect.succeed(e.agentId === undefined && source === 'manual'));
                                        return indexed.report;
                                    }),
                                ),
                                Effect.transposeOption,
                                Effect.map(Option.filter((text) => text !== '')),
                            );
                            return answer.deny === undefined && Option.isSome(report) ? { ...answer, context: [...(answer.context ?? []), report.value] } : answer;
                        }),
                    ),
                    Match.orElse(next),
                ),
        },
        'tool.offer': {
            match: { tool: /memory_remove/u },
            run: Effect.fnUntraced(function* (e: Frozen<Args<'tool.offer'>>, next: NextOf<'tool.offer'>) {
                const [engine, memories] = yield* Effect.all([Engine, Memories]);
                const own = e.provider.plugin === engine.plugin.name;
                const active = yield* Option.fromUndefinedOr(e.agentId).pipe(Option.map(memories.agentRole), Effect.transposeOption, Effect.map(Option.flatten));
                return !own || Option.isSome(active) ? yield* next(e) : { isOffered: false };
            }),
        },
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { indexGuard };
