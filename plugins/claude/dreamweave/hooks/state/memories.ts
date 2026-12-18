import { HarnessError } from '@rasm/claude-harness/errors';
import { Engine } from '@rasm/claude-harness/session/engine';
import { Store } from '@rasm/claude-harness/session/store';
import { run } from '@rasm/process/child/run';
import type { FsStat } from 'claude-code';
import { Array, ByteSize, Cause, Config, Context, Duration, Effect, Equivalence, FileSystem, Function, HashMap, HashSet, Option, Path, Record, Ref, Result, Schema, Semaphore, String, Struct } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { Activity } from '#/hooks/state/activity';

// --- [TYPES] ---------------------------------------------------------------------------

type AgentRole = keyof typeof AGENTS;
type IndexOutcome = { readonly failed: boolean; readonly rows: readonly (typeof IndexRow.Type)[] };
type Fingerprint = { readonly size: number; readonly mtimeMs: number };
type TopicFile = Fingerprint & { readonly name: string; readonly stem: string; readonly fullPath: string };
type RecallCue = { readonly file: TopicFile; readonly score: number };
type Line = Parameters<typeof Activity.plain>[0];

// --- [CONSTANTS] -----------------------------------------------------------------------

const AGENTS = { fork: 'capture', dream: 'dream' } as const;
const SKILL_CACHE_KEY = 'dreamweave:skills';
const INDEX_NAME = 'MEMORY.md';
const VALID_STEM = /^[0-9a-z]+(?:-[0-9a-z]+)*$/v;
const LOADED_AS = { memory: 'AutoMem', user_instruction: 'User', project_instruction: 'Project' } as const;
const SKILL_LIMITS = { bytes: 2 * 1024 * 1024, count: 16 } as const;
const ENCODER = new TextEncoder();
const SAME_SNAPSHOT = Record.makeEquivalence(Equivalence.strictEqual<string>());
const CUE_REELIGIBLE = { turns: 6, scoreRatio: 1.5 } as const;
const EMPTY_SURFACED = { turn: 0, loaded: HashMap.empty<string, Fingerprint>(), cued: HashMap.empty<string, Fingerprint & { readonly turn: number; readonly score: number }>() };
const COUNTS = { insertions: { sign: '+', color: 'diffAdded' }, deletions: { sign: '-', color: 'diffRemoved' } } as const;
const CHANGE_FORMS = {
    added: { verb: 'new', detail: ({ bytes }: { readonly bytes: number }): Line => [ByteSize.format(ByteSize.bytes(bytes))] },
    modified: {
        verb: 'edited',
        detail: (counts: Record.ReadonlyRecord<keyof typeof COUNTS, number>): Line =>
            Array.intersperse(
                Struct.keys(COUNTS).map((key) => ({ text: `${COUNTS[key].sign}${counts[key]}`, color: COUNTS[key].color })),
                ' ',
            ),
    },
    deleted: { verb: 'removed', detail: ({ bytes }: { readonly bytes: number }): Line => [ByteSize.format(ByteSize.bytes(bytes))] },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

class SkillEntry extends Schema.Opaque<SkillEntry>()(Schema.Struct({ name: Schema.NonEmptyString, text: Schema.String })) {}
const SkillCache = Schema.Array(SkillEntry);

const IndexRow = Schema.TaggedUnion({
    Finding: { severity: Schema.Literals(['error', 'warning']), path: Schema.String, line: Schema.Finite, message: Schema.String },
    Change: { path: Schema.String, stem: Schema.String, status: Schema.Literals(Struct.keys(CHANGE_FORMS)), insertions: Schema.Finite, deletions: Schema.Finite, bytes: Schema.Finite, held: Schema.Boolean },
    Head: { commit: Schema.String },
    Reverted: { commit: Schema.String },
    Refusal: { message: Schema.String },
});
const decodeRows = Schema.decodeUnknownEffect(Schema.Array(Schema.fromJsonString(IndexRow)));
const lineOf = IndexRow.match({ Finding: ({ severity, path, line, message }) => [`${severity}: ${path}:${line}: ${message}`], Refusal: ({ message }) => [message], Change: Function.constant([]), Head: Function.constant([]), Reverted: Function.constant([]) });
const fails = IndexRow.matchOrElse({ Finding: ({ severity }) => severity === 'error', Refusal: Function.constTrue }, Function.constFalse);
const stands = IndexRow.matchOrElse({ Finding: Function.constTrue, Refusal: Function.constTrue, Change: ({ held }) => held }, Function.constFalse);
const joined = (parts: readonly string[], separator: string) => Array.match(parts, { onEmpty: Option.none<string>, onNonEmpty: (held) => Option.some(held.join(separator)) });

class IndexStamp extends Schema.Opaque<IndexStamp>()(Schema.Struct({ entries: Schema.Record(Schema.String, Schema.String), script: Schema.String, head: Schema.optionalKey(Schema.String), rows: IndexRow.pipe(Schema.Array, Schema.optionalKey) })) {}

class RecallStats extends Schema.Opaque<RecallStats>()(Schema.Struct({ total: Schema.Finite, counts: Schema.Record(Schema.String, Schema.Finite) })) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const byteLength = (text: string) => ENCODER.encode(text).byteLength;
const sameFingerprint = (a: Fingerprint, b: Fingerprint): boolean => a.size === b.size && a.mtimeMs === b.mtimeMs;
const stampOf = ({ realPath, size, mtimeMs, version }: FsStat) => [realPath, size, mtimeMs, version].join(':');
const isTopicFile = (name: string): boolean => !name.startsWith('.') && name.endsWith('.md') && name !== INDEX_NAME;
const changesOf = ({ rows }: IndexOutcome) =>
    rows.filter(IndexRow.guards.Change).map((change) => {
        const reasons = rows.filter(IndexRow.guards.Finding).flatMap(({ severity, path, message }) => (severity === 'error' && path === change.path ? [message] : []));
        const blocked = change.held ? [['not committed', ...Option.toArray(joined(reasons, '; '))].join(': ')] : [];
        const line: Line = [`${CHANGE_FORMS[change.status].verb} ${change.stem} (`, ...Array.intersperse([CHANGE_FORMS[change.status].detail(change), ...blocked.map(Array.of)], [', ']).flat(), ')'];
        return { held: change.held, line, text: Activity.plain(line) };
    });

const make = Effect.gen(function* () {
    const [engine, store, activity, fs, path, spawner] = yield* Effect.all([Engine, Store, Activity, FileSystem.FileSystem, Path.Path, ChildProcessSpawner.ChildProcessSpawner]);
    const [lock, rootRef, snapshotRef, activeAgents, inFlight, touchedRef, changedRef, ownerPromptRef, announcedRef, surfacedRef] = yield* Effect.all([
        Semaphore.make(1),
        Ref.make(Option.none<string>()),
        Ref.make(Option.none<{ readonly folder: string; readonly entries: Record.ReadonlyRecord<string, string>; readonly head: Option.Option<string> }>()),
        Ref.make(HashMap.empty<string, AgentRole>()),
        Ref.make(HashSet.empty<AgentRole>()),
        Ref.make(false),
        Ref.make(false),
        Ref.make(Option.none<string>()),
        Ref.make(HashSet.empty<string>()),
        Ref.make(EMPTY_SURFACED),
    ]);
    const scriptPath = path.join(engine.plugin.root, 'skills', 'memory', 'scripts', 'index.py');
    const provideSpawner = Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner);
    const realPath = (target: string): Effect.Effect<string> =>
        fs.realPath(target).pipe(
            Effect.catchReason('PlatformError', 'NotFound', () =>
                fs.realPath(path.dirname(target)).pipe(
                    Effect.map((parent) => path.join(parent, path.basename(target))),
                    Effect.orElseSucceed(() => path.resolve(target)),
                ),
            ),
            Effect.orElseSucceed(() => path.resolve(target)),
        );
    const loadedFiles = (kind: keyof typeof LOADED_AS) => engine.usageBreakdown({ breakdown: 'summary' }).pipe(Effect.map(({ context }) => (context.breakdown?.memoryFiles ?? []).filter(({ type }) => type === LOADED_AS[kind]).map(Struct.get('path'))));
    const locateRoot = Effect.fnUntraced(function* (configured: Option.Option<string>) {
        const loaded = yield* loadedFiles('memory').pipe(Effect.map(Array.findFirst((file) => path.basename(file) === INDEX_NAME)), Effect.map(Option.map(path.dirname)));
        const session = yield* engine.info.pipe(Effect.map(({ transcriptPath }) => Option.map(Option.liftPredicate(transcriptPath, String.isNonEmpty), (transcript) => path.join(path.dirname(transcript), 'memory'))));
        const root = yield* Option.map(Option.firstSomeOf([loaded, configured, session]), realPath).pipe(Effect.transposeOption);
        yield* Ref.set(rootRef, root);
        return root;
    });
    const resolveRoot = engine.autoMemory.pipe(
        Effect.flatMap(({ isEnabled, directory }) => (isEnabled ? rootRef.pipe(Ref.get, Effect.flatMap(Option.match({ onSome: Effect.succeedSome, onNone: () => locateRoot(directory) }))) : Effect.succeedNone)),
        Effect.tapError((error) => Effect.logWarning('memory directory unresolved', Cause.fail(error))),
        Effect.orElseSucceed(Option.none<string>),
    );
    const listSnapshot = (folder: string) =>
        engine.files.list(folder).pipe(
            Effect.map((entries) => entries.filter(({ name, kind }) => !name.startsWith('.') && name.endsWith('.md') && kind !== 'dir')),
            Effect.flatMap((entries) =>
                Effect.filterMapEffect(
                    entries,
                    ({ name }) =>
                        engine.files.stat(path.join(folder, name), { resolve: true }).pipe(
                            Effect.map((stat) => Result.succeed([name, stampOf(stat)] as const)),
                            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Result.failVoid)),
                        ),
                    { concurrency: 'unbounded' },
                ),
            ),
            Effect.map(Record.fromEntries),
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Record.empty<string, string>())),
        );
    const listFiles = (folder: string) =>
        engine.files.list(folder).pipe(
            Effect.map((entries) => entries.filter(({ name, kind, isLink }) => isTopicFile(name) && (isLink || kind === 'file'))),
            Effect.flatMap((entries) =>
                Effect.filterMapEffect(
                    entries,
                    ({ name, size, mtimeMs, isLink }) => {
                        const fullPath = path.join(folder, name);
                        const stem = name.slice(0, -3);
                        return isLink
                            ? engine.files.stat(fullPath, { resolve: true }).pipe(
                                  Effect.map((target) => (target.kind === 'file' ? Result.succeed<TopicFile>({ name, stem, fullPath, size: target.size, mtimeMs: target.mtimeMs }) : Result.failVoid)),
                                  Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Result.failVoid)),
                              )
                            : Effect.succeed(Result.succeed<TopicFile>({ name, stem, fullPath, size, mtimeMs }));
                    },
                    { concurrency: 'unbounded' },
                ),
            ),
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<TopicFile>())),
        );
    const roleOf = (type: string) => Array.findFirst(Struct.keys(AGENTS), (role) => type === `${engine.plugin.name}:${AGENTS[role]}`);
    const clearSurfaced = Ref.set(surfacedRef, EMPTY_SURFACED);
    const scriptStamp = engine.files.stat(scriptPath, { resolve: true }).pipe(Effect.map(stampOf));
    const runAndRefresh = Effect.fnUntraced(function* (folder: string, args: readonly string[]) {
        const [before, ran] = yield* Effect.all([
            listSnapshot(folder),
            Effect.gen(function* () {
                const CLAUDE_CODE_SESSION_ID = yield* engine.id;
                const exited = yield* run(['uv', 'run', '--locked', '--script', scriptPath, ...args], { env: { CLAUDE_CODE_SESSION_ID, PYTHON_LAZY_IMPORTS: 'all', UV_CACHE_DIR: undefined }, within: Duration.minutes(2) }).pipe(
                    provideSpawner,
                    Effect.map(({ stdout }) => ({ failed: false, stdout, stderr: '' })),
                    Effect.catchTag('ExitError', ({ stdout, stderr }) => Effect.succeed({ failed: true, stdout, stderr })),
                );
                return yield* decodeRows(exited.stdout.split('\n').filter(String.isNonEmpty)).pipe(
                    Effect.map((rows) => Result.succeed<IndexOutcome>({ failed: exited.failed, rows })),
                    Effect.orElseSucceed(() => Result.fail<IndexOutcome>({ failed: true, rows: [IndexRow.cases.Refusal.make({ message: ['index.py printed no rows', ...Option.toArray(Array.findFirst([exited.stderr, exited.stdout], (output) => Option.liftPredicate(output.trim(), String.isNonEmpty)))].join(': ') })] })),
                );
            }).pipe(Effect.catch((error) => Effect.logWarning('index.py failed', Cause.fail(error)).pipe(Effect.as(Result.fail<IndexOutcome>({ failed: true, rows: [IndexRow.cases.Refusal.make({ message: `index.py did not run: ${error.message}` })] }))))),
        ]);
        const outcome = Result.merge(ran);
        yield* Result.isSuccess(ran)
            ? Effect.all([listSnapshot(folder), Ref.get(snapshotRef)]).pipe(
                  Effect.flatMap(([after, held]) => {
                      const entries = { ...Record.remove(before, INDEX_NAME), ...Record.filter(after, (_, name) => name === INDEX_NAME) };
                      const head = Array.findFirst(outcome.rows, IndexRow.guards.Head).pipe(
                          Option.map(Struct.get('commit')),
                          Option.orElse(() =>
                              held.pipe(
                                  Option.filter((snap) => snap.folder === folder),
                                  Option.flatMap(Struct.get('head')),
                              ),
                          ),
                      );
                      return Effect.all(
                          [
                              Ref.set(snapshotRef, Option.some({ folder, entries, head })),
                              Effect.flatMap(scriptStamp, (script) => store.set(`index:${folder}`, IndexStamp, IndexStamp.make({ entries, script, rows: outcome.rows.filter(stands), ...Record.getSomes({ head }) }))).pipe(Effect.ignore({ log: 'Warn', message: 'index stamp not stored' })),
                          ],
                          { discard: true },
                      );
                  }),
              )
            : Effect.void;
        yield* engine.invalidate('prompt.context');
        return outcome;
    }, Semaphore.withPermit(lock));
    const announce = (outcome: IndexOutcome) =>
        Ref.modify(announcedRef, (seen) => {
            const fresh = changesOf(outcome).filter(({ held, text }) => !held || !HashSet.has(seen, text));
            return [Activity.join(fresh.map(Struct.get('line')), ', '), HashSet.union(seen, HashSet.fromIterable(fresh.flatMap(({ held, text }) => (held ? [text] : []))))] as const;
        }).pipe(Effect.flatMap(Option.match({ onNone: () => Effect.void, onSome: (line) => activity.notice(['memory: ', ...line]) })));
    const reindex = (folder: string, { source, since }: { readonly source: 'manual' | AgentRole; readonly since?: string | undefined }) =>
        runAndRefresh(folder, ['--source', source, ...Array.fromNullishOr(since).flatMap((commit) => ['--since', commit]), folder]).pipe(
            Effect.tap((outcome) => (source !== 'dream' && changesOf(outcome).some(({ held }) => !held) ? Ref.set(changedRef, true) : Effect.void)),
            Effect.tap((outcome) => (source === 'manual' ? announce(outcome) : Effect.void)),
        );
    const hostPid = Config.Int('CLAUDE_PID').pipe(Effect.orElseSucceed(() => 0));
    return {
        realPath,
        resolveRoot,
        setRoot: (folder: string) => Effect.flatMap(realPath(folder), (resolved) => Ref.set(rootRef, Option.some(resolved))),
        loadedFiles,
        listFiles,
        seedSnapshot: Effect.fnUntraced(function* (folder: string) {
            const held = yield* Ref.get(snapshotRef);
            yield* Option.exists(held, (snap) => snap.folder === folder) ? Effect.void : listSnapshot(folder).pipe(Effect.flatMap((entries) => Ref.set(snapshotRef, Option.some({ folder, entries, head: Option.none() }))));
        }),
        detectDirty: Effect.fnUntraced(function* (folder: string) {
            const [current, held] = yield* Effect.all([listSnapshot(folder), Ref.get(snapshotRef)]);
            return held.pipe(
                Option.filter((snap) => snap.folder === folder),
                Option.exists(({ entries }) => !SAME_SNAPSHOT(current, entries)),
            );
        }),
        reindex,
        reindexChanged: Effect.fnUntraced(function* (folder: string) {
            const [entries, script, stamp] = yield* Effect.all([listSnapshot(folder), scriptStamp, store.get(`index:${folder}`, IndexStamp).pipe(Effect.orElseSucceed(Option.none<IndexStamp>))], { concurrency: 'unbounded' });
            return yield* stamp.pipe(
                Option.filter((held) => held.script === script && SAME_SNAPSHOT(entries, held.entries)),
                Option.match({ onSome: ({ head, rows = [] }) => Ref.set(snapshotRef, Option.some({ folder, entries, head: Option.fromUndefinedOr(head) })).pipe(Effect.as<IndexOutcome>({ failed: rows.some(fails), rows }), Effect.tap(announce)), onNone: () => reindex(folder, { source: 'manual' }) }),
            );
        }),
        head: (folder: string) =>
            snapshotRef.pipe(
                Ref.get,
                Effect.map((held) =>
                    held.pipe(
                        Option.filter((snap) => snap.folder === folder),
                        Option.flatMap(Struct.get('head')),
                    ),
                ),
            ),
        undoDream: (folder: string) => runAndRefresh(folder, ['--undo', folder]),
        removeTopic: Effect.fnUntraced(function* (folder: string, stem: string, source: 'manual' | AgentRole) {
            const target = path.join(folder, `${stem}.md`);
            const refuse = (detail: string) => Effect.fail(HarnessError.of({ _tag: 'Refused', event: 'tool.run', detail }, stem));
            yield* VALID_STEM.test(stem) ? Effect.void : refuse(`invalid memory stem "${stem}"`);
            yield* (yield* fs.exists(target)) ? Effect.void : refuse(`${stem}.md does not exist`);
            const link = new RegExp(`\\[\\[${RegExp.escape(stem)}(?:[\\|#][^\\]]*)?\\]\\]`, 'v');
            const linkers = yield* Effect.filter(
                (yield* listFiles(folder)).filter((file) => file.stem !== stem),
                ({ fullPath }) => Effect.map(fs.readFileString(fullPath), (content) => link.test(content)),
                { concurrency: 'unbounded' },
            );
            yield* Array.isReadonlyArrayEmpty(linkers) ? Effect.void : refuse(`${stem} is still linked by ${linkers.map(Struct.get('stem')).join(', ')}; update or remove those links first`);
            yield* fs.remove(target);
            return yield* reindex(folder, { source });
        }),
        saveSkill: (name: string, text: string) =>
            (name !== '' && byteLength(text) <= SKILL_LIMITS.bytes
                ? store
                      .update(SKILL_CACHE_KEY, SkillCache, (current) => {
                          const added = SkillEntry.make({ name, text });
                          const [, kept] = Array.mapAccum(
                              Array.prepend(
                                  Option.getOrElse(current, Array.empty).filter((entry) => entry.name !== name),
                                  added,
                              ),
                              { bytes: 0, count: 0 },
                              (used, entry) => {
                                  const nextBytes = used.bytes + byteLength(entry.text);
                                  const nextCount = used.count + 1;
                                  return nextBytes <= SKILL_LIMITS.bytes && nextCount <= SKILL_LIMITS.count ? [{ bytes: nextBytes, count: nextCount }, Option.some(entry)] : [used, Option.none()];
                              },
                          );
                          return Option.some(Array.getSomes(kept));
                      })
                      .pipe(Effect.ignore({ log: 'Warn', message: 'skill cache not stored' }), Effect.annotateLogs({ skill: name }))
                : Effect.void
            ).pipe(Effect.asVoid),
        getSkills: (names: readonly string[]) =>
            store.get(SKILL_CACHE_KEY, SkillCache).pipe(
                Effect.tapError((error) => Effect.logWarning('skill cache unread', Cause.fail(error))),
                Effect.orElseSucceed(Option.none),
                Effect.map((cached) => {
                    const wanted = new Set(names);
                    return Record.fromEntries(Option.getOrElse(cached, Array.empty).flatMap(({ name, text }) => (wanted.has(name) ? ([[name, text]] as const) : [])));
                }),
            ),
        recordRecalls: Effect.fnUntraced(function* (folder: string, stems: readonly string[]) {
            const wanted = new Set(stems);
            const matched = (yield* listFiles(folder)).filter(({ stem }) => wanted.has(stem));
            yield* Array.isReadonlyArrayNonEmpty(matched)
                ? Effect.all(
                      [
                          Ref.update(surfacedRef, (held) => ({ ...held, loaded: matched.reduce((acc, { stem, size, mtimeMs }) => HashMap.set(acc, stem, { size, mtimeMs }), held.loaded) })),
                          store
                              .update(`recall:${folder}`, RecallStats, (current) => {
                                  const base = Option.getOrElse(current, () => RecallStats.make({ total: 0, counts: {} }));
                                  const counts = matched.reduce<Record.ReadonlyRecord<string, number>>((acc, { stem }) => Record.set(acc, stem, (acc[stem] ?? 0) + 1), base.counts);
                                  return Option.some(RecallStats.make({ total: base.total + 1, counts }));
                              })
                              .pipe(Effect.ignore({ log: 'Warn', message: 'memory recalls not counted' })),
                      ],
                      { discard: true },
                  )
                : Effect.void;
        }),
        recallStats: (folder: string) => store.get(`recall:${folder}`, RecallStats).pipe(Effect.map(Option.getOrElse(() => RecallStats.make({ total: 0, counts: {} })))),
        markLoadedFile: (folder: string, name: string) =>
            engine.files.stat(path.join(folder, name), { resolve: true }).pipe(
                Effect.flatMap((target) => (target.kind === 'file' ? surfacedRef.pipe(Ref.update((held) => ({ ...held, loaded: HashMap.set(held.loaded, name.slice(0, -3), { size: target.size, mtimeMs: target.mtimeMs }) }))) : Effect.void)),
                Effect.ignore({ log: 'Warn', message: 'loaded memory not marked' }),
            ),
        canCue: surfacedRef.pipe(
            Ref.get,
            Effect.map(
                ({ loaded, cued, turn }) =>
                    ({ file, score }: RecallCue) =>
                        !loaded.pipe(
                            HashMap.get(file.stem),
                            Option.exists((seen) => sameFingerprint(seen, file)),
                        ) &&
                        !cued.pipe(
                            HashMap.get(file.stem),
                            Option.exists((prev) => sameFingerprint(prev, file) && turn - prev.turn < CUE_REELIGIBLE.turns && score < prev.score * CUE_REELIGIBLE.scoreRatio),
                        ),
            ),
        ),
        recordCues: (cues: readonly RecallCue[]) => Ref.update(surfacedRef, (held) => ({ ...held, turn: held.turn + 1, cued: cues.reduce((acc, { file, score }) => HashMap.set(acc, file.stem, { size: file.size, mtimeMs: file.mtimeMs, turn: held.turn, score }), held.cued) })),
        clearSurfaced,
        roleOf,
        registerAgent: (agentId: string, role: AgentRole) => Ref.update(activeAgents, HashMap.set(agentId, role)),
        unregisterAgent: (agentId: string) => Ref.update(activeAgents, HashMap.remove(agentId)),
        unregisterRole: (role: AgentRole) =>
            Ref.update(
                activeAgents,
                HashMap.filter((held) => held !== role),
            ),
        agentRole: (agentId: string | undefined) =>
            Option.fromUndefinedOr(agentId).pipe(
                Option.map(
                    Effect.fnUntraced(function* (held: string) {
                        const direct = HashMap.get(yield* Ref.get(activeAgents), held);
                        return yield* Option.match(direct, {
                            onSome: Effect.succeedSome,
                            onNone: () =>
                                inFlight.pipe(
                                    Ref.get,
                                    Effect.flatMap((running) =>
                                        HashSet.size(running) === 0
                                            ? Effect.succeedNone
                                            : engine.agents.pipe(
                                                  Effect.map((listed) => Option.flatMap(Record.get(listed, held), ({ type }) => roleOf(type))),
                                                  Effect.tap((found) => Option.map(found, (role) => Ref.update(activeAgents, HashMap.set(held, role))).pipe(Effect.transposeOption)),
                                              ),
                                    ),
                                ),
                        });
                    }),
                ),
                Effect.transposeOption,
                Effect.map(Option.flatten),
            ),
        withSingleFlight: <A, E, R>(role: AgentRole, effect: Effect.Effect<A, E, R>): Effect.Effect<Option.Option<A>, E, R> =>
            Effect.uninterruptibleMask((restore) =>
                Ref.modify(inFlight, (held) => (HashSet.has(held, role) ? ([false, held] as const) : ([true, HashSet.add(held, role)] as const))).pipe(Effect.flatMap((acquired) => (acquired ? restore(effect).pipe(Effect.asSome, Effect.ensuring(Ref.update(inFlight, HashSet.remove(role)))) : Effect.succeedNone))),
            ),
        isInFlight: (role: AgentRole) => inFlight.pipe(Ref.get, Effect.map(HashSet.has(role))),
        markTouched: Ref.set(touchedRef, true),
        wasTouchedThisTurn: Ref.get(touchedRef),
        resetTurn: Ref.set(touchedRef, false),
        hasChanged: Ref.get(changedRef),
        recordPrompt: (owner: Option.Option<string>, isMidTurn: boolean) => (!isMidTurn || Option.isSome(owner) ? Ref.set(ownerPromptRef, owner) : Effect.void),
        consumeOwnerPrompt: Ref.getAndSet(ownerPromptRef, Option.none<string>()),
        resetSession: Effect.all([Ref.set(rootRef, Option.none()), Ref.set(snapshotRef, Option.none()), Ref.set(touchedRef, false), Ref.set(changedRef, false), Ref.set(ownerPromptRef, Option.none()), Ref.set(announcedRef, HashSet.empty()), clearSurfaced], { discard: true }),
        hostPid,
    } as const;
});

// --- [SERVICES] ------------------------------------------------------------------------

class Memories extends Context.Service<Memories>()('@rasm/dreamweave/hooks/state/memories', { make }) {
    static readonly indexName = INDEX_NAME;
    static readonly agents = AGENTS;
    static readonly isTopicFile = isTopicFile;
    static readonly report = ({ rows }: IndexOutcome): Option.Option<string> => joined(rows.flatMap(lineOf), '\n');
    static readonly describe = (outcome: IndexOutcome): Option.Option<Line> => Activity.join(changesOf(outcome).map(Struct.get('line')), ', ');
    static readonly reverted = ({ rows }: IndexOutcome): Option.Option<string> => Array.findFirst(rows, IndexRow.guards.Reverted).pipe(Option.map(Struct.get('commit')));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Memories };
