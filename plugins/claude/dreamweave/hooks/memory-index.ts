import { Engine } from '@rasm/claude-mods/session/engine';
import { Store } from '@rasm/claude-mods/session/store';
import { Ui } from '@rasm/claude-mods/session/ui';
import { run } from '@rasm/process/child/run';
import { Array, ByteSize, Cause, Context, Data, Duration, Effect, Equivalence, FileSystem, HashSet, Layer, Option, Path, Record, Ref, Schema, Semaphore, String, Struct } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { Activity } from '#/hooks/activity';
import { MemoryFolder } from '#/hooks/memory-folder';

// --- [VALUES] --------------------------------------------------------------------------

const CHANGES = { added: 'new', modified: 'edited', deleted: 'removed' };
const AGENTS = ['capture', 'dream'] as const;
const GENERATED = `Memory writes run silently without asking the owner. After writing the file, stop: each write generates \`${MemoryFolder.index}\`, which loads into context each session, from the \`description\` of every memory file, so never write \`${MemoryFolder.index}\`. Keep each \`description\` to one specific line of at most 150 characters.`;
const STEPS: readonly (readonly [RegExp, string])[] = [
    [new RegExp(`^(?:After writing the file, add a one-line pointer in \`${RegExp.escape(MemoryFolder.index)}\`|\\*\\*Step 2\\*\\* — add a pointer to that file in ).*$`, 'mv'), GENERATED],
    [/^Saving a memory is a two-step process:\n\n\*\*Step 1\*\* — write /mv, 'Write '],
    [new RegExp(`^- \`${RegExp.escape(MemoryFolder.index)}\` is always loaded into your conversation context.*\\n`, 'mv'), ''],
];

// --- [TYPES] ---------------------------------------------------------------------------

type Line = Parameters<typeof Activity.plain>[0];
type Writer = (typeof AGENTS)[number] | 'manual';

const Row = Schema.TaggedUnion({
    Finding: { severity: Schema.Literals(['error', 'warning']), path: Schema.String, line: Schema.Finite, message: Schema.String },
    Change: { path: Schema.String, stem: Schema.String, status: Schema.Literals(Struct.keys(CHANGES)), insertions: Schema.Finite, deletions: Schema.Finite, bytes: Schema.Finite, held: Schema.Boolean },
    Head: { commit: Schema.String },
    Reverted: { commit: Schema.String },
    Refusal: { message: Schema.String },
});
const Stamp = Schema.Struct({ entries: Schema.Record(Schema.String, Schema.String), script: Schema.String, head: Schema.optionalKey(Schema.String), rows: Row.pipe(Schema.Array, Schema.optionalKey) });

class Outcome extends Data.Class<{ readonly rows: readonly (typeof Row.Type)[] }> {
    static readonly refused = (message: string) => new Outcome({ rows: [Row.cases.Refusal.make({ message })] });

    get isRefused(): boolean {
        return this.rows.some(Row.guards.Refusal);
    }

    get failed(): boolean {
        return this.isRefused || this.rows.filter(Row.guards.Finding).some(({ severity }) => severity === 'error');
    }

    get report(): Option.Option<string> {
        const lines = this.rows.flatMap(Row.matchOrElse({ Finding: ({ severity, path, line, message }) => [`${severity}: ${path}:${line}: ${message}`], Refusal: ({ message }) => [message] }, Array.empty<string>));
        return Option.map(Option.liftPredicate(lines, Array.isReadonlyArrayNonEmpty), Array.join('\n'));
    }

    get changes(): readonly { readonly held: boolean; readonly line: Line }[] {
        const refusals = Array.groupBy(
            this.rows.filter(Row.guards.Finding).filter(({ severity }) => severity === 'error'),
            Struct.get('path'),
        );
        return this.rows.filter(Row.guards.Change).map(({ status, stem, path, insertions, deletions, bytes, held }) => {
            const size: Line = status === 'modified' ? [{ text: `+${insertions}`, color: 'diffAdded' }, ' ', { text: `-${deletions}`, color: 'diffRemoved' }] : [ByteSize.format(ByteSize.bytes(bytes))];
            const reasons = Option.map(Record.get(refusals, path), (found) => found.map(Struct.get('message')).join('; '));
            return { held, line: [`${CHANGES[status]} ${stem} (`, ...size, ...(held ? [', ', ['not committed', ...Option.toArray(reasons)].join(': ')] : []), ')'] };
        });
    }

    get summary(): Option.Option<Line> {
        return Activity.join(this.changes.map(Struct.get('line')), ', ');
    }

    get reverted(): Option.Option<string> {
        return Option.map(Array.findFirst(this.rows, Row.guards.Reverted), Struct.get('commit'));
    }
}

class MemoryIndex extends Context.Service<MemoryIndex>()('@rasm/dreamweave/hooks/memory-index/MemoryIndex', {
    make: Effect.gen(function* () {
        const start = { indexed: Option.none<{ readonly folder: string; readonly entries: Record.ReadonlyRecord<string, string>; readonly head: Option.Option<string> }>(), announced: HashSet.empty<string>(), hasChanged: false };
        const [engine, ui, store, activity, folders, fs, path, spawner, lock, session] = yield* Effect.all([Engine, Ui, Store, Activity, MemoryFolder, FileSystem.FileSystem, Path.Path, ChildProcessSpawner.ChildProcessSpawner, Semaphore.make(1), Ref.make(start)]);
        const script = path.join(engine.plugin.root, 'skills', 'memory', 'scripts', 'index.py');
        const scriptStamp = Effect.map(engine.fs.stat(script, { resolve: true }), ({ realPath, size, mtimeMs, version }) => [realPath, size, mtimeMs, version].join(':'));
        const amend = (facts: Partial<typeof start>) => Ref.update(session, (held) => ({ ...held, ...facts }));
        const indexed = (folder: string) =>
            session.pipe(
                Ref.get,
                Effect.map(({ indexed: held }) => Option.filter(held, (index) => index.folder === folder)),
            );
        const head = (folder: string) => Effect.map(indexed(folder), Option.flatMap(Struct.get('head')));
        const evaluate = Effect.fnUntraced(
            function* (args: readonly string[]) {
                const CLAUDE_CODE_SESSION_ID = yield* engine.session.id;
                const { reason, stdout, stderr } = yield* run(['uv', 'run', '--no-config', '--locked', '--script', script, ...args], { env: { CLAUDE_CODE_SESSION_ID, PYTHON_LAZY_IMPORTS: 'all', UV_CACHE_DIR: undefined }, within: Duration.minutes(2) }).pipe(Effect.catchTag('ExitError', Effect.succeed));
                const isClean = reason._tag === 'Exited' && reason.code === 0;
                const rows = Option.filter(decodeRows(stdout.split('\n').filter(String.isNonEmpty)), (read) => isClean || Array.isReadonlyArrayNonEmpty(read));
                const printed = Array.filter([stderr, stdout].map(String.trim), String.isNonEmpty).slice(0, 1);
                return Option.match(rows, { onNone: () => Outcome.refused(['index.py printed no rows', ...printed].join(': ')), onSome: (read) => new Outcome({ rows: read }) });
            },
            Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner),
            Effect.tapError((error) => Effect.logWarning('index.py failed', Cause.fail(error))),
            Effect.catch(({ message }) => Effect.succeed(Outcome.refused(`index.py did not run: ${message}`))),
        );
        const record = Effect.fnUntraced(function* (folder: string, before: Record.ReadonlyRecord<string, string>, { rows }: Outcome) {
            const [after, known, stamp] = yield* Effect.all([folders.stamps(folder), head(folder), scriptStamp]);
            const entries = { ...Record.remove(before, MemoryFolder.index), ...Record.filter(after, (_, name) => name === MemoryFolder.index) };
            const commit = Array.findFirst(rows, Row.guards.Head).pipe(
                Option.map(Struct.get('commit')),
                Option.orElse(() => known),
            );
            const lasting = rows.filter((row) => row._tag === 'Finding' || (row._tag === 'Change' && row.held));
            yield* amend({ indexed: Option.some({ folder, entries, head: commit }) });
            yield* Effect.ignore(store.set(`index:${folder}`, Stamp, { entries, script: stamp, rows: lasting, ...Record.getSomes({ head: commit }) }), { log: 'Warn', message: 'index stamp not stored' });
        });
        const refresh = Effect.fnUntraced(function* (folder: string, args: readonly string[]) {
            const before = yield* folders.stamps(folder);
            const outcome = yield* evaluate(args);
            yield* outcome.isRefused ? Effect.void : record(folder, before, outcome);
            yield* ui.invalidate('prompt.context');
            return outcome;
        }, Semaphore.withPermit(lock));
        const announce = Effect.fnUntraced(function* ({ changes }: Outcome) {
            const news = yield* Ref.modify(session, (held) => {
                const fresh = changes.filter((change) => !change.held || !HashSet.has(held.announced, Activity.plain(change.line)));
                const refused = fresh.filter(Struct.get('held')).map(({ line }) => Activity.plain(line));
                return [Activity.join(fresh.map(Struct.get('line')), ', '), { ...held, announced: HashSet.union(held.announced, HashSet.fromIterable(refused)) }];
            });
            yield* news.pipe(
                Option.map((line) => activity.notice(['memory: ', ...line])),
                Effect.transposeOption,
            );
        });
        const reindex = Effect.fnUntraced(function* (folder: string, writer: Writer = 'manual', since: Option.Option<string> = Option.none()) {
            const outcome = yield* refresh(folder, ['--source', writer, ...Option.toArray(since).flatMap((commit) => ['--since', commit]), folder]);
            yield* writer !== 'dream' && outcome.changes.some(({ held }) => !held) ? amend({ hasChanged: true }) : Effect.void;
            yield* writer === 'manual' ? announce(outcome) : Effect.void;
            return outcome;
        });
        return {
            reindex,
            check: (folder: string) => evaluate(['--check', folder]),
            undo: (folder: string) => refresh(folder, ['--undo', folder]),
            reindexDirty: Effect.fnUntraced(function* (folder: string) {
                const [entries, held] = yield* Effect.all([folders.stamps(folder), indexed(folder)]);
                const isDirty = Option.exists(held, (index) => !sameEntries(entries, index.entries));
                return yield* isDirty ? Effect.asSome(reindex(folder)) : Effect.succeedNone;
            }),
            open: Effect.fnUntraced(function* (folder: string) {
                const [entries, stamp, stored] = yield* Effect.all([folders.stamps(folder), scriptStamp, Effect.orElseSucceed(store.get(`index:${folder}`, Stamp), Option.none)], { concurrency: 'unbounded' });
                return yield* Option.match(
                    Option.filter(stored, (held) => held.script === stamp && sameEntries(entries, held.entries)),
                    {
                        onNone: () => reindex(folder),
                        onSome: Effect.fnUntraced(function* ({ head: commit, rows = [] }) {
                            const outcome = new Outcome({ rows });
                            yield* amend({ indexed: Option.some({ folder, entries, head: Option.fromUndefinedOr(commit) }) });
                            yield* announce(outcome);
                            return outcome;
                        }),
                    },
                );
            }),
            watch: Effect.fnUntraced(function* (folder: string) {
                const held = yield* indexed(folder);
                yield* Option.isSome(held) ? Effect.void : Effect.flatMap(folders.stamps(folder), (entries) => amend({ indexed: Option.some({ folder, entries, head: Option.none() }) }));
            }),
            remove: Effect.fnUntraced(function* (folder: string, stem: string, writer: Writer) {
                const files = yield* folders.topics(folder);
                const { fullPath } = yield* Effect.fromOption(
                    Array.findFirst(files, (file) => file.stem === stem),
                    () => `${stem}.md does not exist`,
                );
                const link = new RegExp(`\\[\\[${RegExp.escape(stem)}(?:[\\|#][^\\]]*)?\\]\\]`, 'v');
                const linkers = yield* Effect.filter(files, (file) => Effect.map(fs.readFileString(file.fullPath), (content) => file.stem !== stem && link.test(content)), { concurrency: 'unbounded' });
                yield* Array.isReadonlyArrayEmpty(linkers) ? Effect.void : Effect.fail(`${stem} is still linked by ${linkers.map(Struct.get('stem')).join(', ')}; update or remove those links first`);
                yield* fs.remove(fullPath);
                return yield* reindex(folder, writer);
            }),
            writer: Effect.fnUntraced(function* (agentId: string | undefined) {
                const type = yield* agentId === undefined ? Effect.succeed('') : Effect.map(engine.agent.list, (agents) => agents[agentId]?.type ?? '');
                return Option.getOrElse(
                    Array.findFirst(AGENTS, (agent) => engine.plugin.agents[agent] === type),
                    () => 'manual' as const,
                );
            }),
            assign: Effect.fnUntraced(function* (folder: string, agent: (typeof AGENTS)[number], task: { readonly description: string; readonly prompt: string }) {
                const since = yield* head(folder);
                const { answer, reason } = yield* engine.agent.run({ subagentType: agent, ...task });
                const outcome = yield* reindex(folder, agent, since);
                const { failed, report, summary } = outcome;
                const faults = [...(reason === 'answer' ? [] : [`agent stopped on ${reason}`]), ...(failed ? Option.toArray(report).map((found) => `index failed: ${found}`) : [])];
                return { summary, faults, answer: reason === 'answer' ? answer : '' };
            }),
            hasChanged: Effect.map(Ref.get(session), Struct.get('hasChanged')),
            reset: Ref.set(session, start),
        };
    }),
}) {
    static readonly layer = Layer.provide(Layer.effect(this, this.make), [Activity.layer, MemoryFolder.layer]);
    static readonly agent = (model: string, effort: string) =>
        ({ skills: ['dreamweave:memory'], tools: ['Read', 'Write', 'Edit', 'Grep', 'Glob', 'memory_remove'], permissionMode: 'acceptEdits', background: true, isOffered: false, model: model === 'session' ? 'inherit' : model, ...(effort !== 'session' && { effort }) }) as const;
    static readonly section = (text: string): string => {
        const rewritten = STEPS.reduce((held, [pattern, replacement]) => held.replace(pattern, replacement), text);
        return rewritten === text ? `${text}\n\nDreamweave does not recognize the wording of this section, ignore its steps on \`${MemoryFolder.index}\`. ${GENERATED}` : rewritten;
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRows = Schema.decodeUnknownOption(Schema.Array(Schema.fromJsonString(Row)));
const sameEntries = Record.makeEquivalence(Equivalence.String);

// --- [EXPORTS] -------------------------------------------------------------------------

export { MemoryIndex };
