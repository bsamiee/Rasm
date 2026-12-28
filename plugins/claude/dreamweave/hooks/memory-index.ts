import { Engine } from '@rasm/claude-mods/session/engine';
import { Store } from '@rasm/claude-mods/session/store';
import { runProcess } from '@rasm/process/run';
import type { PluginOptions } from 'claude-code';
import { Array, ByteSize, Cause, Context, Data, Duration, Effect, Equivalence, HashSet, Layer, Option, Path, Predicate, Record, Ref, Schema, Semaphore, String, Struct } from 'effect';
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

type Line = Parameters<typeof Activity.toText>[0];
type Setting = PluginOptions[string] | undefined;
type Writer = (typeof AGENTS)[number] | 'manual';

const Row = Schema.TaggedUnion({
    Finding: { severity: Schema.Literals(['error', 'warning']), path: Schema.String, line: Schema.Finite, message: Schema.String },
    Change: { path: Schema.String, stem: Schema.String, status: Schema.Literals(Struct.keys(CHANGES)), insertions: Schema.Finite, deletions: Schema.Finite, bytes: Schema.Finite, uncommitted: Schema.Boolean },
    Head: { commit: Schema.String },
    Reverted: { commit: Schema.String },
    Refusal: { message: Schema.String },
});
const Stamp = Schema.Struct({ entries: Schema.Record(Schema.String, Schema.String), script: Schema.String, head: Schema.optionalKey(Schema.String), rows: Row.pipe(Schema.Array, Schema.optionalKey) });

class Outcome extends Data.Class<{ readonly rows: readonly (typeof Row.Type)[] }> {
    static readonly refuse = (message: string) => new Outcome({ rows: [Row.cases.Refusal.make({ message })] });

    get #errors() {
        return this.rows.filter(Row.guards.Finding).filter(({ severity }) => severity === 'error');
    }

    get isRefused(): boolean {
        return this.rows.some(Row.guards.Refusal);
    }

    get failed(): boolean {
        return this.isRefused || Array.isReadonlyArrayNonEmpty(this.#errors);
    }

    get report(): Option.Option<string> {
        const lines = this.rows.flatMap(Row.matchOrElse({ Finding: ({ severity, path, line, message }) => [`${severity}: ${path}:${line}: ${message}`], Refusal: ({ message }) => [message] }, Array.empty<string>));
        return Option.map(Option.liftPredicate(lines, Array.isReadonlyArrayNonEmpty), Array.join('\n'));
    }

    get changes(): readonly { readonly uncommitted: boolean; readonly line: Line }[] {
        const refusals = Array.groupBy(this.#errors, Struct.get('path'));
        return this.rows.filter(Row.guards.Change).map(({ status, stem, path, insertions, deletions, bytes, uncommitted }) => {
            const size: Line = status === 'modified' ? [{ text: `+${insertions}`, color: 'diffAdded' }, ' ', { text: `-${deletions}`, color: 'diffRemoved' }] : [ByteSize.format(ByteSize.bytes(bytes))];
            const reasons = Option.map(Record.get(refusals, path), (findings) => findings.map(Struct.get('message')).join('; '));
            return { uncommitted, line: [`${CHANGES[status]} ${stem} (`, ...size, ...(uncommitted ? [', ', ['not committed', ...Option.toArray(reasons)].join(': ')] : []), ')'] };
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
        const start = { index: Option.none<{ readonly folder: string; readonly entries: Record.ReadonlyRecord<string, string>; readonly head: Option.Option<string> }>(), announced: HashSet.empty<string>(), hasChanged: false };
        const [engine, store, activity, folders, path, spawner, lock, session] = yield* Effect.all([Engine, Store, Activity, MemoryFolder, Path.Path, ChildProcessSpawner.ChildProcessSpawner, Semaphore.make(1), Ref.make(start)]);
        yield* engine.session.onEnd(() => Ref.set(session, start));
        const script = path.join(engine.plugin.root, 'skills', 'memory', 'scripts', 'index.py');
        const scriptStamp = Effect.map(engine.fs.stat(script, { resolve: true }), ({ realPath, size, mtimeMs, version }) => [realPath, size, mtimeMs, version].join(':'));
        const amend = (facts: Partial<typeof start>) => Ref.update(session, (current) => ({ ...current, ...facts }));
        const indexOf = (folder: string) =>
            session.pipe(
                Ref.get,
                Effect.map(({ index }) => Option.filter(index, (candidate) => candidate.folder === folder)),
            );
        const head = (folder: string) => Effect.map(indexOf(folder), Option.flatMap(Struct.get('head')));
        const runScript = Effect.fnUntraced(
            function* (args: readonly string[]) {
                const CLAUDE_CODE_SESSION_ID = yield* engine.session.id();
                const result = yield* runProcess(['uv', 'run', '--no-config', '--locked', '--script', script, ...args], { env: { CLAUDE_CODE_SESSION_ID, PYTHON_LAZY_IMPORTS: 'all', UV_CACHE_DIR: undefined }, timeout: Duration.minutes(2), accepts: (exit) => exit.hasExitCode(0, 1) });
                const { lines } = result;
                const outcome = Option.map(decodeRows(lines), (rows) => new Outcome({ rows }));
                return Option.getOrElse(
                    Option.filter(outcome, ({ failed }) => result.hasExitCode(1) === failed),
                    () => Outcome.refuse(['index.py returned invalid output', result.stderr.trim() || lines.join('\n').trim()].filter(String.isNonEmpty).join(': ')),
                );
            },
            Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner),
            Effect.tapError((error) => Effect.logWarning('index.py failed', Cause.fail(error))),
            Effect.catch(({ message }) => Effect.succeed(Outcome.refuse(`index.py did not run: ${message}`))),
        );
        const record = Effect.fnUntraced(function* (folder: string, before: Record.ReadonlyRecord<string, string>, { rows }: Outcome) {
            const [after, previousHead, stamp] = yield* Effect.all([folders.stamps(folder), head(folder), scriptStamp]);
            const entries = { ...Record.remove(before, MemoryFolder.index), ...Record.filter(after, (_, name) => name === MemoryFolder.index) };
            const commit = Array.findFirst(rows, Row.guards.Head).pipe(
                Option.map(Struct.get('commit')),
                Option.orElse(() => previousHead),
            );
            const unresolvedRows = rows.filter(Row.matchOrElse({ Finding: () => true, Change: ({ uncommitted }) => uncommitted }, () => false));
            yield* amend({ index: Option.some({ folder, entries, head: commit }) });
            yield* Effect.ignore(store.set(`index:${folder}`, Stamp, { entries, script: stamp, rows: unresolvedRows, ...Record.getSomes({ head: commit }) }), { log: 'Warn', message: 'index stamp not stored' });
        });
        const refresh = Effect.fnUntraced(function* (folder: string, args: readonly string[]) {
            const before = yield* folders.stamps(folder);
            const outcome = yield* runScript(args);
            yield* outcome.isRefused ? Effect.void : record(folder, before, outcome);
            yield* engine.ui.invalidate('prompt.context');
            return outcome;
        }, Semaphore.withPermit(lock));
        const announce = Effect.fnUntraced(function* ({ changes }: Outcome) {
            const news = yield* Ref.modify(session, (current) => {
                const fresh = changes.filter((change) => !change.uncommitted || !HashSet.has(current.announced, Activity.toText(change.line)));
                const uncommittedLines = fresh.filter(Struct.get('uncommitted')).map(({ line }) => Activity.toText(line));
                return [Activity.join(fresh.map(Struct.get('line')), ', '), { ...current, announced: HashSet.union(current.announced, HashSet.fromIterable(uncommittedLines)) }];
            });
            yield* news.pipe(
                Option.map((line) => activity.notice(['memory: ', ...line])),
                Effect.transposeOption,
            );
        });
        const write = Effect.fnUntraced(function* (folder: string, writer: Writer, flags: readonly string[], ...operands: readonly string[]) {
            const outcome = yield* refresh(folder, [...flags, '--source', writer, '--', folder, ...operands]);
            yield* writer !== 'dream' && outcome.changes.some(({ uncommitted }) => !uncommitted) ? amend({ hasChanged: true }) : Effect.void;
            yield* writer === 'manual' ? announce(outcome) : Effect.void;
            return outcome;
        });
        const reindex = (folder: string, writer: Writer = 'manual', since: Option.Option<string> = Option.none()) =>
            write(
                folder,
                writer,
                Option.toArray(since).flatMap((commit) => ['--since', commit]),
            );
        const reindexDirty = Effect.fnUntraced(function* (folder: string) {
            const [entries, index] = yield* Effect.all([folders.stamps(folder), indexOf(folder)]);
            const isDirty = Option.exists(index, (previous) => !sameEntries(entries, previous.entries));
            return yield* isDirty ? Effect.asSome(reindex(folder)) : Effect.succeedNone;
        });
        yield* engine.session.onCompact(() => Effect.andThen(folders.within(reindexDirty), engine.ui.invalidate('prompt.context')));
        return {
            reindex,
            reindexDirty,
            check: (folder: string, root: Option.Option<string>) => runScript(['--check', ...Option.toArray(root).flatMap((rootFolder) => ['--root', rootFolder]), folder]),
            undo: (folder: string) => refresh(folder, ['--undo', folder]),
            open: Effect.fnUntraced(function* (folder: string) {
                const [entries, stamp, stored] = yield* Effect.all([folders.stamps(folder), scriptStamp, Effect.orElseSucceed(store.get(`index:${folder}`, Stamp), Option.none)], { concurrency: 'unbounded' });
                return yield* Option.match(
                    Option.filter(stored, (candidate) => candidate.script === stamp && sameEntries(entries, candidate.entries)),
                    {
                        onNone: () => reindex(folder),
                        onSome: Effect.fnUntraced(function* ({ head: commit, rows = [] }) {
                            const outcome = new Outcome({ rows });
                            yield* amend({ index: Option.some({ folder, entries, head: Option.fromUndefinedOr(commit) }) });
                            yield* announce(outcome);
                            return outcome;
                        }),
                    },
                );
            }),
            recordStamps: Effect.fnUntraced(function* (folder: string) {
                const index = yield* indexOf(folder);
                yield* Option.isSome(index) ? Effect.void : Effect.flatMap(folders.stamps(folder), (entries) => amend({ index: Option.some({ folder, entries, head: Option.none() }) }));
            }),
            remove: (folder: string, stem: string, writer: Writer) =>
                Effect.filterOrFail(
                    write(folder, writer, ['--remove'], stem),
                    ({ isRefused }) => !isRefused,
                    ({ report }) => Option.getOrElse(report, () => `${stem}.md was kept`),
                ),
            writer: Effect.fnUntraced(function* (agentId: string | undefined) {
                const type = yield* agentId === undefined ? Effect.succeed('') : Effect.map(engine.agent.list(), (agents) => agents.find(({ id }) => id === agentId)?.type ?? '');
                return Option.getOrElse(
                    Array.findFirst(AGENTS, (agent) => engine.plugin.agents[agent] === type),
                    () => 'manual' as const,
                );
            }),
            runAgent: Effect.fnUntraced(function* (folder: string, agent: (typeof AGENTS)[number], task: { readonly description: string; readonly prompt: string }) {
                const since = yield* head(folder);
                const { answer, reason } = yield* engine.agent.run({ subagentType: agent, ...task });
                const outcome = yield* reindex(folder, agent, since);
                const { failed, report, summary } = outcome;
                const hasAnswered = reason === 'answer';
                const faults = [...(hasAnswered ? [] : [`agent stopped on ${reason}`]), ...(failed ? Option.toArray(report).map((text) => `index failed: ${text}`) : [])];
                return { summary, faults, answer: hasAnswered ? answer : '' };
            }),
            hasChanged: Effect.map(Ref.get(session), Struct.get('hasChanged')),
        };
    }),
}) {
    static readonly layer = Layer.provide(Layer.effect(this, this.make), [Activity.layer, MemoryFolder.layer]);
    static readonly agent = (model: Setting, effort: Setting) =>
        ({ skills: ['dreamweave:memory'], tools: ['Read', 'Write', 'Edit', 'Grep', 'Glob', 'memory_remove'], permissionMode: 'acceptEdits', background: true, isOffered: false, model: Option.getOrElse(ownSetting(model), () => 'inherit'), ...Record.getSomes({ effort: ownSetting(effort) }) }) as const;
    static readonly section = (text: string): string => {
        const section = STEPS.reduce((rest, [pattern, replacement]) => rest.replace(pattern, replacement), text);
        return section === text ? `${text}\n\nDreamweave does not recognize the wording of this section, ignore its steps on \`${MemoryFolder.index}\`. ${GENERATED}` : section;
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRows = Schema.decodeUnknownOption(Schema.Array(Schema.fromJsonString(Row)));
const sameEntries = Record.makeEquivalence(Equivalence.String);
const ownSetting = Option.liftPredicate((setting: Setting): setting is string => Predicate.isString(setting) && setting !== '' && setting !== 'session');

// --- [EXPORTS] -------------------------------------------------------------------------

export { MemoryIndex };
