import type { ModError } from '@rasm/claude-mods/errors';
import { runHook } from '@rasm/claude-mods/hooks/run';
import { Mod } from '@rasm/claude-mods/mod';
import { registerMod } from '@rasm/claude-mods/register';
import { CurrentToolCall } from '@rasm/claude-mods/session/current-tool-call';
import { ModElement } from '@rasm/claude-mods/session/element';
import { Engine } from '@rasm/claude-mods/session/engine';
import { Ui } from '@rasm/claude-mods/session/ui';
import type { AgentReportResult, InstructionFile, On, PluginOptions, PromptOrigin } from 'claude-code';
import { Array, Effect, FileSystem, HashMap, Layer, Match, Option, Predicate, Schema, Stream } from 'effect';
import { Tool, Toolkit } from 'effect/ai';
import { Activity } from '#/hooks/activity';
import { Capture } from '#/hooks/capture';
import { Consolidation } from '#/hooks/consolidation';
import { MemoryFolder } from '#/hooks/memory-folder';
import { MemoryIndex } from '#/hooks/memory-index';
import { Recall } from '#/hooks/recall';
import { Settings } from '#/hooks/settings';
import { SkillTexts } from '#/hooks/skill-texts';

// --- [VALUES] --------------------------------------------------------------------------

const RECALLED = /\b(?<stem>[0-9a-z]+(?:-[0-9a-z]+)*)\.md\b/gv;
const OWNER: ReadonlySet<PromptOrigin['kind']> = new Set(['bridge', 'composer', 'sdk']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSettings = Schema.decodeUnknownSync(Settings);
const decodeFile = Schema.decodeUnknownOption(Schema.Struct({ file_path: Schema.String }));

const draw = (line: Parameters<typeof Activity.plain>[0], tone: Omit<Extract<ModElement, { readonly _tag: 'Text' }>, '_tag' | 'children'>) => line.map((run): ModElement => (Predicate.isString(run) ? ModElement.Text({ ...tone, children: run }) : ModElement.Text({ color: run.color, children: run.text })));

const openIndex = Effect.fnUntraced(function* (file: InstructionFile) {
    const [folders, index, fs] = yield* Effect.all([MemoryFolder, MemoryIndex, FileSystem.FileSystem]);
    const folder = yield* folders.set(file.path);
    const { failed, report } = yield* index.open(folder);
    const content = yield* Effect.orElseSucceed(fs.readFileString(file.path), () => file.content);
    return { file: { ...file, content }, blocks: failed ? Option.toArray(report).map((text) => ({ name: 'memoryIndex', text })) : [] };
});

const finishTurn = Effect.fnUntraced(function* (folder: string, isFresh: boolean) {
    const [engine, index, capture, consolidation] = yield* Effect.all([Engine, MemoryIndex, Capture, Consolidation]);
    const outcome = yield* index.reindexDirty(folder);
    yield* outcome.pipe(
        Option.flatMap(({ report }) => report),
        Option.map((text) => engine.session.append(text)),
        Effect.transposeOption,
    );
    yield* consolidation.count(folder);
    const isDue = yield* consolidation.isDue(folder);
    const captured = isFresh && Option.isNone(outcome) ? capture.run(folder) : Effect.void;
    yield* isDue ? consolidation.detach(folder) : captured;
});

const undo = Effect.fnUntraced(function* (folder: string) {
    const { reverted, report, summary } = yield* MemoryIndex.use((index) => index.undo(folder));
    return Option.match(reverted, { onNone: () => Option.getOrElse(report, () => ''), onSome: (commit) => [`dream undo: reverted ${commit}`, ...Option.toArray(summary).map(Activity.plain)].join(' — ') });
});

const answerDream = Effect.fnUntraced(function* (args: string) {
    const [engine, folders, consolidation] = yield* Effect.all([Engine, MemoryFolder, Consolidation]);
    const [folder, { isEnabled }] = yield* Effect.all([folders.current, engine.autoMemory]);
    const text = Option.match(folder, {
        onNone: () => Effect.succeed(isEnabled ? 'dream: no memory directory resolved yet' : 'dream: auto memory is off in this session'),
        onSome: (at) =>
            Match.value(args.trim().toLowerCase()).pipe(
                Match.withReturnType<Effect.Effect<string, unknown, MemoryIndex>>(),
                Match.when('', () => Effect.map(consolidation.run(at), ({ line }) => Activity.plain(line))),
                Match.when('undo', () => undo(at)),
                Match.orElse(() => Effect.succeed('usage: /dream [undo]')),
            ),
    });
    return { text: yield* text, isTextDisplayOnly: true as const };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const toolkit = Toolkit.make(
    Tool.make('memory_remove', {
        description: 'Removes one topic memory file from the memory directory after verifying no other memory links to it, then regenerates MEMORY.md',
        parameters: Schema.Struct({ stem: Schema.NonEmptyString.annotate({ description: 'Kebab-case memory file stem without .md extension' }) }),
        success: Schema.String,
        failure: Schema.String,
        dependencies: [MemoryFolder, MemoryIndex, CurrentToolCall],
    }),
);

const tools = toolkit.toLayer({
    memory_remove: Effect.fnUntraced(
        function* ({ stem }) {
            const [folders, index, { agentId }] = yield* Effect.all([MemoryFolder, MemoryIndex, CurrentToolCall]);
            const writer = yield* index.writer(agentId);
            const removed = yield* folders.within((folder) => index.remove(folder, stem, writer));
            const { report } = yield* Effect.fromOption(removed, () => 'memory directory is not resolved');
            return [`removed ${stem}.md`, ...Option.toArray(report)].join('\n');
        },
        Effect.mapError((failure) => `memory_remove: ${Predicate.isString(failure) ? failure : failure.message}`),
    ),
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

function register(on: On, options: PluginOptions) {
    const settings = decodeSettings(options);
    const mod = new Mod({
        toolkit,
        agents: { capture: Capture.agent(settings), dream: Consolidation.agent(settings) },
        commands: { dream: { description: 'Consolidate auto-memory, or undo the latest consolidation', argumentHint: '[undo]' } },
        layer: Layer.mergeAll(tools, Activity.layer, MemoryFolder.layer, MemoryIndex.layer, Recall.layer, SkillTexts.layer, Capture.layer(settings), Consolidation.layer(settings)),
        render: {
            state: Stream.unwrap(Activity.use(({ shown }) => Effect.succeed(shown))),
            SessionMode: (_, { marks }, next) => Array.match(marks, { onEmpty: () => next(), onNonEmpty: (held) => Effect.map(next(), (modes) => ModElement.Box({ gap: 1, children: [modes, ...held.map(({ line, color }) => ModElement.Text({ children: draw(line, { color }) }))] })) }),
            Placed: ({ props: { id, plugin } }, { notices }, next) => notices.pipe(HashMap.get(id), Option.match({ onNone: () => next(), onSome: (line) => Effect.succeed(ModElement.Text({ italic: true, children: draw([`${plugin}: `, ...line], { dimColor: true }) })) })),
        },
    });
    registerMod(on, options, mod);
    on('prompt.section', { name: 'memory' }, (_, e, next) => next(e).then((answer) => (answer.text === null ? answer : { ...answer, text: MemoryIndex.section(answer.text) })));
    on('prompt.context', ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.gen(function* () {
                const answer = yield* proceed(e);
                const { blocks, instructionFiles = [] } = answer;
                const opened = yield* Effect.forEach(instructionFiles, (file) => (file.kind === 'memory' ? openIndex(file) : Effect.succeed({ file, blocks: [] })));
                const reports = opened.flatMap((held) => held.blocks);
                return { ...answer, ...(answer.instructionFiles !== undefined && { blocks: [...blocks.filter(({ name }) => name !== 'memoryIndex'), ...reports], instructionFiles: opened.map(({ file }) => file) }) };
            }),
        ),
    );
    on('prompt.attachment', { type: 'invoked_skills' }, ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.gen(function* () {
                const [answer, texts] = yield* Effect.all([proceed(e), SkillTexts]);
                return { ...answer, text: yield* texts.restore(answer.text) };
            }),
        ),
    );
    on('prompt.attachment', { type: 'relevant_memories' }, ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.gen(function* () {
                const [answer, folders, recall] = yield* Effect.all([proceed(e), MemoryFolder, Recall]);
                const recalled = (answer.text ?? '').matchAll(RECALLED).map(({ groups }) => groups?.['stem'] ?? '');
                yield* e.agentId === undefined ? folders.within((folder) => recall.read(folder, recalled.toArray())) : Effect.void;
                return answer;
            }),
        ),
    );
    on('skill.prompt', ($, e, next) => runHook($, mod, next, (proceed) => Effect.tap(proceed(e), ({ text }) => SkillTexts.use((texts) => texts.save(e.skill, text)))));
    on('prompt.submit', ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.gen(function* () {
                const [recall, capture] = yield* Effect.all([Recall, Capture]);
                const isOwner = OWNER.has(e.origin.kind) && e.isMeta !== true && e.command === undefined;
                const { hits, context } = isOwner ? yield* recall.cue(e.text) : { hits: [], context: [] };
                const answer = yield* proceed(Array.isReadonlyArrayEmpty(context) ? e : { ...e, context: [...(e.context ?? []), ...context] });
                const isSent = answer.drop === undefined;
                yield* isSent ? capture.prompted(isOwner, e.turnId !== undefined) : Effect.void;
                yield* isSent && isOwner ? recall.advance(hits) : Effect.void;
                return answer;
            }),
        ),
    );
    on('turn.start', ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.gen(function* () {
                const [folders, index] = yield* Effect.all([MemoryFolder, MemoryIndex]);
                yield* e.agentId === undefined ? folders.within(index.watch) : Effect.void;
                return yield* proceed(e);
            }),
        ),
    );
    on('session.end', { reason: ['clear', 'resume'] }, ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.gen(function* () {
                const [answer, folders, index, recall, capture] = yield* Effect.all([proceed(e), MemoryFolder, MemoryIndex, Recall, Capture]);
                yield* Effect.all([folders.forget, index.reset, recall.forget, capture.end], { discard: true });
                return answer;
            }),
        ),
    );
    on('session.compact', { messages: {} }, ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.gen(function* () {
                const [answer, ui, folders, index, recall] = yield* Effect.all([proceed(e), Ui, MemoryFolder, MemoryIndex, Recall]);
                const refresh = Effect.all([recall.forget, folders.within(index.reindexDirty), ui.invalidate('prompt.context')], { discard: true });
                yield* answer.skip === undefined && e.trigger !== 'precompute' && e.agentId === undefined ? refresh : Effect.void;
                return answer;
            }),
        ),
    );
    on('tool.offer', { tool: /__memory_remove$/v }, ($, e, next) => runHook($, mod, next, (proceed) => Engine.use(({ plugin }) => (e.provider.plugin === plugin.name && !Object.values(plugin.agents).includes(e.subagentType ?? '') ? Effect.succeed({ isOffered: false }) : proceed(e)))));
    on('tool.check', { tool: ['Edit', 'Write'], agentId: /./v }, ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.gen(function* () {
                const [folders, index] = yield* Effect.all([MemoryFolder, MemoryIndex]);
                const writer = yield* index.writer(e.agentId);
                const entry = yield* decodeFile(e.input).pipe(Option.match({ onNone: () => Effect.succeedNone, onSome: ({ file_path }) => folders.entry(file_path) }));
                const isTopic = Option.exists(entry, ({ isIndex }) => !isIndex);
                return yield* writer === 'manual' || isTopic ? proceed(e) : Effect.succeed({ decision: 'deny' as const, reason: `dreamweave: memory agents may only write direct topic .md files inside the memory directory (never ${MemoryFolder.index})` });
            }),
        ),
    ).catch(() => ({ decision: 'deny', reason: 'dreamweave: memory write guard failed' }));
    on('tool.call', { tool: ['Edit', 'Write'], file_path: /\.md$/v }, ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.gen(function* () {
                const [folders, index, recall, capture] = yield* Effect.all([MemoryFolder, MemoryIndex, Recall, Capture]);
                const entry = Option.getOrUndefined(yield* folders.entry(e.file_path));
                const answer = yield* entry?.isIndex === true ? Effect.succeed({ deny: `${MemoryFolder.index}: generated from each memory file's description on every write, edit that description` }) : proceed(e);
                const isWritten = answer.deny === undefined && answer.isError !== true;
                return yield* entry === undefined || !isWritten
                    ? Effect.succeed(answer)
                    : Effect.gen(function* () {
                          yield* e.agentId === undefined ? Effect.andThen(capture.touch, recall.load(entry.folder, [entry.stem])) : Effect.void;
                          const { report } = yield* index.reindex(entry.folder, yield* index.writer(e.agentId));
                          return { ...answer, context: [...(answer.context ?? []), ...Option.toArray(report)] };
                      });
            }),
        ),
    );
    on('tool.call', { tool: 'Read', file_path: /\.md$/v }, ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.gen(function* () {
                const [answer, folders, recall] = yield* Effect.all([proceed(e), MemoryFolder, Recall]);
                const isRead = e.agentId === undefined && answer.deny === undefined && answer.isError !== true;
                const entry = isRead ? yield* folders.entry(e.file_path) : Option.none();
                yield* entry.pipe(
                    Option.map(({ folder, stem }) => recall.read(folder, [stem])),
                    Effect.transposeOption,
                );
                return answer;
            }),
        ),
    );
    on('agent.report', ($, e, next) => runHook($, mod, next, (proceed) => Engine.use(({ plugin }): Effect.Effect<AgentReportResult, ModError> => (Object.values(plugin.agents).includes(e.subagentType) ? Effect.succeed({ consumed: e.subagentType }) : proceed(e)))));
    on('turn.complete', ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.gen(function* () {
                const [answer, folders, capture] = yield* Effect.all([proceed(e), MemoryFolder, Capture]);
                const isFresh = e.agentId === undefined && (yield* capture.end);
                yield* e.agentId === undefined && e.reason === 'answer' ? folders.within((folder) => finishTurn(folder, isFresh)) : Effect.void;
                return answer;
            }),
        ),
    );
    on('command.run', { command: 'dream' }, ($, e, next) => runHook($, mod, next, () => answerDream(e.args))).catch((_, e, next) => ({ text: `/${e.command} failed: ${next.error.message ?? next.error.kind}`, isTextDisplayOnly: true }));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
