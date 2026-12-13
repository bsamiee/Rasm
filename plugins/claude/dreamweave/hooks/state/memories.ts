import type { HarnessError } from '@rasm/claude-harness/errors';
import { Engine } from '@rasm/claude-harness/session/engine';
import { Store } from '@rasm/claude-harness/session/store';
import { run } from '@rasm/process/child/run';
import { Array, ByteSize, Context, Duration, Effect, Equivalence, FileSystem, Function, HashMap, HashSet, Layer, Match, Option, Path, type PlatformError, Record, Ref, Result, Schema, Semaphore, String, Struct } from 'effect';
import { ChildProcessSpawner } from 'effect/process';

// --- [TYPES] ---------------------------------------------------------------------------

type AgentRole = 'fork' | 'dream';
type IndexOutcome = { readonly failed: boolean; readonly rows: readonly (typeof IndexRow.Type)[] };
type Fingerprint = { readonly size: number; readonly mtimeMs: number };
type TopicFile = Fingerprint & { readonly name: string; readonly stem: string; readonly fullPath: string };
type RecallCue = { readonly file: TopicFile; readonly score: number };

// --- [CONSTANTS] -----------------------------------------------------------------------

const SKILL_CACHE_KEY = 'dreamweave:skills';
const SKILL_LIMITS = { bytes: 2 * 1024 * 1024, count: 16 } as const;
const ENCODER = new TextEncoder();
const SAME_SNAPSHOT = Record.makeEquivalence(Equivalence.strictEqual<string>());
const CUE_REELIGIBLE = { turns: 6, scoreRatio: 1.5 } as const;
const EMPTY_SURFACED = { turn: 0, loaded: HashMap.empty<string, Fingerprint>(), cued: HashMap.empty<string, Fingerprint & { readonly turn: number; readonly score: number }>() };
const CHANGE_FORMS = {
    added: { verb: 'new', detail: ({ bytes }: { readonly bytes: number }) => ByteSize.format(ByteSize.bytes(bytes)) },
    modified: { verb: 'edited', detail: ({ insertions, deletions }: { readonly insertions: number; readonly deletions: number }) => `+${insertions} -${deletions}` },
    deleted: { verb: 'removed', detail: ({ bytes }: { readonly bytes: number }) => ByteSize.format(ByteSize.bytes(bytes)) },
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
const lineOf = IndexRow.match({
    Finding: ({ severity, path, line, message }) => [`${severity}: ${path}:${line}: ${message}`],
    Refusal: ({ message }) => [message],
    Change: Function.constant([]),
    Head: Function.constant([]),
    Reverted: Function.constant([]),
});
const joined = (parts: readonly string[], separator: string) => Array.match(parts, { onEmpty: Option.none<string>, onNonEmpty: (held) => Option.some(held.join(separator)) });

class IndexStamp extends Schema.Opaque<IndexStamp>()(Schema.Struct({ entries: Schema.Record(Schema.String, Schema.String), head: Schema.optionalKey(Schema.String) })) {}

class RecallStats extends Schema.Opaque<RecallStats>()(Schema.Struct({ total: Schema.Finite, counts: Schema.Record(Schema.String, Schema.Finite) })) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const byteLength = (text: string) => ENCODER.encode(text).byteLength;
const sameFingerprint = (a: Fingerprint, b: Fingerprint): boolean => a.size === b.size && a.mtimeMs === b.mtimeMs;

// --- [SERVICES] ------------------------------------------------------------------------

class Memories extends Context.Service<
    Memories,
    {
        readonly realPath: (target: string) => Effect.Effect<string>;
        readonly resolveRoot: Effect.Effect<Option.Option<string>>;
        readonly setRoot: (folder: string) => Effect.Effect<void>;
        readonly listFiles: (folder: string) => Effect.Effect<readonly TopicFile[], PlatformError.PlatformError>;
        readonly listSnapshot: (folder: string) => Effect.Effect<Record.ReadonlyRecord<string, string>, PlatformError.PlatformError>;
        readonly seedSnapshot: (folder: string) => Effect.Effect<void, PlatformError.PlatformError>;
        readonly detectDirty: (folder: string) => Effect.Effect<boolean, PlatformError.PlatformError>;
        readonly reindex: (folder: string, options: { readonly source: 'manual' | AgentRole; readonly since?: string | undefined }) => Effect.Effect<IndexOutcome, PlatformError.PlatformError | HarnessError>;
        readonly reindexChanged: (folder: string) => Effect.Effect<IndexOutcome, PlatformError.PlatformError | HarnessError>;
        readonly head: (folder: string) => Effect.Effect<Option.Option<string>>;
        readonly undoDream: (folder: string) => Effect.Effect<IndexOutcome, PlatformError.PlatformError>;
        readonly saveSkill: (name: string, text: string) => Effect.Effect<void>;
        readonly getSkills: (names: readonly string[]) => Effect.Effect<Record.ReadonlyRecord<string, string>>;
        readonly recordRecalls: (folder: string, stems: readonly string[]) => Effect.Effect<void, PlatformError.PlatformError>;
        readonly recallStats: (folder: string) => Effect.Effect<RecallStats, HarnessError>;
        readonly markLoadedFile: (folder: string, name: string) => Effect.Effect<void>;
        readonly canCue: Effect.Effect<(cue: RecallCue) => boolean>;
        readonly recordCues: (cues: readonly RecallCue[]) => Effect.Effect<void>;
        readonly clearSurfaced: Effect.Effect<void>;
        readonly registerAgent: (agentId: string, role: AgentRole) => Effect.Effect<void>;
        readonly unregisterAgent: (agentId: string) => Effect.Effect<void>;
        readonly unregisterRole: (role: AgentRole) => Effect.Effect<void>;
        readonly agentRole: (agentId: string) => Effect.Effect<Option.Option<AgentRole>, HarnessError>;
        readonly withSingleFlight: <A, E, R>(role: AgentRole, effect: Effect.Effect<A, E, R>) => Effect.Effect<Option.Option<A>, E, R>;
        readonly isInFlight: (role: AgentRole) => Effect.Effect<boolean>;
        readonly markTouched: Effect.Effect<void>;
        readonly wasTouchedThisTurn: Effect.Effect<boolean>;
        readonly resetTurn: Effect.Effect<void>;
        readonly recordPromptOrigin: (isOwner: boolean, isMidTurn: boolean) => Effect.Effect<void>;
        readonly consumeOwnerPrompted: Effect.Effect<boolean>;
        readonly resetSession: Effect.Effect<void>;
        readonly hostPid: Effect.Effect<number>;
    }
>()('@rasm/dreamweave/hooks/state/memories') {
    static readonly indexName = 'MEMORY.md';
    static readonly validStem = /^[a-z0-9]+(?:-[a-z0-9]+)*$/u;
    static readonly isTopicFile = (name: string): boolean => !name.startsWith('.') && name.endsWith('.md') && name !== Memories.indexName;
    static readonly report = ({ rows }: IndexOutcome): Option.Option<string> => joined(rows.flatMap(lineOf), '\n');
    static readonly describe = ({ rows }: IndexOutcome): Option.Option<string> =>
        joined(
            rows.filter(IndexRow.guards.Change).map((change) => `${CHANGE_FORMS[change.status].verb} ${change.stem} (${CHANGE_FORMS[change.status].detail(change)}${change.held ? ', not committed' : ''})`),
            ', ',
        );
    static readonly reverted = ({ rows }: IndexOutcome): Option.Option<string> => Array.findFirst(rows, IndexRow.guards.Reverted).pipe(Option.map(Struct.get('commit')));
    static readonly layer = Layer.effect(
        this,
        Effect.gen(function* () {
            const [engine, store, fs, path, spawner] = yield* Effect.all([Engine, Store, FileSystem.FileSystem, Path.Path, ChildProcessSpawner.ChildProcessSpawner]);
            const [lock, rootRef, snapshotRef, pythonRef, activeAgents, inFlight, touchedRef, ownerPromptedRef, pidRef, surfacedRef] = yield* Effect.all([
                Semaphore.make(1),
                Ref.make(Option.none<string>()),
                Ref.make(Option.none<{ readonly folder: string; readonly entries: Record.ReadonlyRecord<string, string>; readonly head: Option.Option<string> }>()),
                Ref.make(Option.none<string>()),
                Ref.make(HashMap.empty<string, AgentRole>()),
                Ref.make(HashSet.empty<AgentRole>()),
                Ref.make(false),
                Ref.make(false),
                Ref.make(Option.none<number>()),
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
            const projectRootKey = Effect.all([engine.repo, engine.root]).pipe(Effect.map(([repo, fallback]) => `root:${Option.match(repo, { onSome: Struct.get('root'), onNone: () => fallback })}`));
            const fallbackRoot = Effect.gen(function* () {
                const configured = yield* engine.settings.key('autoMemoryDirectory').pipe(Effect.map(Option.flatMap(Schema.decodeUnknownOption(Schema.NonEmptyString))));
                const derived = yield* Option.match(configured, {
                    onSome: (dir) => realPath(dir).pipe(Effect.asSome),
                    onNone: () =>
                        engine.info.pipe(
                            Effect.map(({ transcriptPath }) => (transcriptPath === '' ? Option.none<string>() : Option.some(path.join(path.dirname(transcriptPath), 'memory')))),
                            Effect.flatMap((dir) => Option.map(dir, realPath).pipe(Effect.transposeOption)),
                        ),
                });
                yield* Option.map(derived, (dir) => Ref.set(rootRef, Option.some(dir))).pipe(Effect.transposeOption);
                return derived;
            });
            const resolveRoot = Effect.gen(function* () {
                const cached = yield* Ref.get(rootRef);
                return yield* Option.match(cached, {
                    onSome: Effect.succeedSome,
                    onNone: Effect.fnUntraced(function* () {
                        const key = yield* projectRootKey;
                        const stored = yield* store.get(key, Schema.NonEmptyString);
                        const normalized = yield* Option.map(stored, realPath).pipe(Effect.transposeOption);
                        yield* Option.map(normalized, (dir) => Ref.set(rootRef, Option.some(dir))).pipe(Effect.transposeOption);
                        return yield* Option.match(normalized, { onSome: Effect.succeedSome, onNone: () => fallbackRoot });
                    }),
                });
            }).pipe(
                Effect.tapError((error) => Effect.logWarning('memory directory unresolved', error)),
                Effect.orElseSucceed(Option.none),
            );
            const listSnapshot = (folder: string) =>
                engine.files.list(folder).pipe(
                    Effect.map((entries) => entries.filter(({ name, kind }) => !name.startsWith('.') && name.endsWith('.md') && kind !== 'dir')),
                    Effect.flatMap((entries) =>
                        Effect.filterMapEffect(
                            entries,
                            ({ name }) =>
                                engine.files.stat(path.join(folder, name), { resolve: true }).pipe(
                                    Effect.map(({ size, mtimeMs, version }) => Result.succeed([name, `${size}:${mtimeMs}:${version ?? 0}`] as const)),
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
                    Effect.map((entries) => entries.filter(({ name, kind, isLink }) => Memories.isTopicFile(name) && (isLink || kind === 'file'))),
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
            const clearSurfaced = Ref.set(surfacedRef, EMPTY_SURFACED);
            const pythonKey = `python:${scriptPath}`;
            const syncPython = Effect.gen(function* () {
                yield* run(['uv', 'sync', '--locked', '--script', scriptPath], { within: Duration.minutes(2) }).pipe(provideSpawner);
                const found = yield* run(['uv', 'python', 'find', '--script', scriptPath], { within: Duration.seconds(30) }).pipe(provideSpawner);
                const resolved = found.stdout.trim();
                yield* Ref.set(pythonRef, Option.some(resolved));
                yield* store.set(pythonKey, Schema.NonEmptyString, resolved).pipe(Effect.ignore({ log: 'Warn', message: 'index interpreter not stored' }));
                return resolved;
            });
            const getPython = pythonRef.pipe(
                Ref.get,
                Effect.flatMap(
                    Option.match({
                        onSome: Effect.succeed,
                        onNone: () => store.get(pythonKey, Schema.NonEmptyString).pipe(Effect.orElseSucceed(() => Option.none<string>()), Effect.flatMap(Option.match({ onSome: (stored) => Ref.set(pythonRef, Option.some(stored)).pipe(Effect.as(stored)), onNone: () => syncPython }))),
                    }),
                ),
            );
            const runAndRefresh = Effect.fnUntraced(function* (folder: string, args: readonly string[]) {
                const ran = yield* Effect.gen(function* () {
                    const [CLAUDE_CODE_SESSION_ID, python] = yield* Effect.all([engine.id, getPython]);
                    const invoke = (interpreter: string) => run([interpreter, '-X', 'lazy_imports=all', scriptPath, ...args], { env: { CLAUDE_CODE_SESSION_ID }, within: Duration.minutes(2) }).pipe(provideSpawner);
                    const exited = yield* invoke(python).pipe(
                        Effect.catchIf(
                            (error) => (error._tag === 'PlatformError' && error.reason._tag === 'NotFound') || (error._tag === 'ExitError' && error.stderr.includes('ModuleNotFoundError')),
                            () => Ref.set(pythonRef, Option.none()).pipe(Effect.andThen(syncPython), Effect.flatMap(invoke)),
                        ),
                        Effect.map(({ stdout }) => ({ failed: false, stdout, stderr: '' })),
                        Effect.catchTag('ExitError', ({ stdout, stderr }) => Effect.succeed({ failed: true, stdout, stderr })),
                    );
                    return yield* decodeRows(exited.stdout.split('\n').filter(String.isNonEmpty)).pipe(
                        Effect.map((rows) => Result.succeed<IndexOutcome>({ failed: exited.failed, rows })),
                        Effect.orElseSucceed(() =>
                            Result.fail<IndexOutcome>({ failed: true, rows: [IndexRow.cases.Refusal.make({ message: ['index.py printed no rows', ...Option.toArray(Array.findFirst([exited.stderr, exited.stdout], (output) => Option.liftPredicate(output.trim(), String.isNonEmpty)))].join(': ') })] }),
                        ),
                    );
                }).pipe(
                    Effect.catch((error) => Effect.logWarning('index.py failed', error).pipe(Effect.as(Result.fail<IndexOutcome>({ failed: true, rows: [IndexRow.cases.Refusal.make({ message: `index.py did not run: ${error.message}` })] })))),
                    Semaphore.withPermit(lock),
                );
                const outcome = Result.merge(ran);
                yield* Result.isSuccess(ran)
                    ? Effect.all([listSnapshot(folder), Ref.get(snapshotRef)]).pipe(
                          Effect.flatMap(([entries, held]) => {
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
                                      (outcome.failed ? store.remove(`index:${folder}`) : store.set(`index:${folder}`, IndexStamp, IndexStamp.make({ entries, ...Record.getSomes({ head }) }))).pipe(Effect.ignore({ log: 'Warn', message: 'index stamp not stored' })),
                                  ],
                                  { discard: true },
                              );
                          }),
                      )
                    : Effect.void;
                yield* engine.invalidate('prompt.context');
                return outcome;
            });
            const reindex = (folder: string, { source, since }: { readonly source: 'manual' | AgentRole; readonly since?: string | undefined }) =>
                runAndRefresh(folder, ['--source', source, ...Array.fromNullishOr(since).flatMap((commit) => ['--since', commit]), folder]).pipe(
                    Effect.tap((outcome) => (source === 'manual' ? Option.match(Memories.describe(outcome), { onNone: () => Effect.void, onSome: (text) => engine.deliver(Engine.Delivery.Transcript({ text: `memory: ${text}` })) }) : Effect.void)),
                );
            const hostPid = pidRef.pipe(
                Ref.get,
                Effect.flatMap(
                    Option.match({
                        onSome: Effect.succeed,
                        onNone: () =>
                            run(['sh', '-c', 'printf %s "$PPID"'], { within: Duration.seconds(5) }).pipe(
                                provideSpawner,
                                Effect.map(({ stdout }) => Number(stdout.trim())),
                                Effect.filterOrElse(
                                    (pid) => Number.isInteger(pid) && pid > 0,
                                    () => Effect.succeed(0),
                                ),
                                Effect.orElseSucceed(() => 0),
                                Effect.tap((pid) => Ref.set(pidRef, Option.some(pid))),
                            ),
                    }),
                ),
            );
            return {
                realPath,
                resolveRoot,
                setRoot: Effect.fnUntraced(function* (folder: string) {
                    const resolved = yield* realPath(folder);
                    yield* Ref.set(rootRef, Option.some(resolved));
                    yield* projectRootKey.pipe(
                        Effect.flatMap((key) => store.set(key, Schema.NonEmptyString, resolved)),
                        Effect.ignore({ log: 'Warn', message: 'memory directory not stored' }),
                    );
                }),
                listFiles,
                listSnapshot,
                seedSnapshot: Effect.fnUntraced(function* (folder: string) {
                    const held = yield* Ref.get(snapshotRef);
                    yield* Option.exists(held, (snap) => snap.folder === folder) ? Effect.void : listSnapshot(folder).pipe(Effect.flatMap((entries) => Ref.set(snapshotRef, Option.some({ folder, entries, head: Option.none() }))));
                }),
                detectDirty: Effect.fnUntraced(function* (folder: string) {
                    const [current, held] = yield* Effect.all([listSnapshot(folder), Ref.get(snapshotRef)]);
                    return held.pipe(
                        Option.filter((snap) => snap.folder === folder),
                        Option.match({
                            onSome: ({ entries }) => !SAME_SNAPSHOT(current, entries),
                            onNone: () => false,
                        }),
                    );
                }),
                reindex,
                reindexChanged: Effect.fnUntraced(function* (folder: string) {
                    const [entries, stamp] = yield* Effect.all([listSnapshot(folder), store.get(`index:${folder}`, IndexStamp).pipe(Effect.orElseSucceed(Option.none))]);
                    return yield* Option.match(
                        Option.filter(stamp, (held) => SAME_SNAPSHOT(entries, held.entries)),
                        {
                            onSome: ({ head }) => Ref.set(snapshotRef, Option.some({ folder, entries, head: Option.fromUndefinedOr(head) })).pipe(Effect.as<IndexOutcome>({ failed: false, rows: [] })),
                            onNone: () => reindex(folder, { source: 'manual' }),
                        },
                    );
                }),
                head: (folder) =>
                    snapshotRef.pipe(
                        Ref.get,
                        Effect.map((held) =>
                            held.pipe(
                                Option.filter((snap) => snap.folder === folder),
                                Option.flatMap(Struct.get('head')),
                            ),
                        ),
                    ),
                undoDream: (folder) => runAndRefresh(folder, ['--undo', folder]),
                saveSkill: (name, text) =>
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
                getSkills: (names) =>
                    store.get(SKILL_CACHE_KEY, SkillCache).pipe(
                        Effect.tapError((error) => Effect.logWarning('skill cache unread', error)),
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
                recallStats: (folder) => store.get(`recall:${folder}`, RecallStats).pipe(Effect.map(Option.getOrElse(() => RecallStats.make({ total: 0, counts: {} })))),
                markLoadedFile: (folder, name) =>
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
                recordCues: (cues) => Ref.update(surfacedRef, (held) => ({ ...held, turn: held.turn + 1, cued: cues.reduce((acc, { file, score }) => HashMap.set(acc, file.stem, { size: file.size, mtimeMs: file.mtimeMs, turn: held.turn, score }), held.cued) })),
                clearSurfaced,
                registerAgent: (agentId, role) => Ref.update(activeAgents, HashMap.set(agentId, role)),
                unregisterAgent: (agentId) => Ref.update(activeAgents, HashMap.remove(agentId)),
                unregisterRole: (role) =>
                    Ref.update(
                        activeAgents,
                        HashMap.filter((held) => held !== role),
                    ),
                agentRole: Effect.fnUntraced(function* (agentId: string) {
                    const direct = HashMap.get(yield* Ref.get(activeAgents), agentId);
                    return yield* Option.match(direct, {
                        onSome: Effect.succeedSome,
                        onNone: () =>
                            inFlight.pipe(
                                Ref.get,
                                Effect.flatMap((running) =>
                                    HashSet.size(running) === 0
                                        ? Effect.succeedNone
                                        : engine.agents.pipe(
                                              Effect.map((listed) =>
                                                  Option.flatMap(Record.get(listed, agentId), ({ type }) =>
                                                      Match.value(type).pipe(
                                                          Match.when(`${engine.plugin.name}:capture`, () => Option.some<AgentRole>('fork')),
                                                          Match.when(`${engine.plugin.name}:dream`, () => Option.some<AgentRole>('dream')),
                                                          Match.orElse(() => Option.none<AgentRole>()),
                                                      ),
                                                  ),
                                              ),
                                              Effect.tap((found) => Option.map(found, (role) => Ref.update(activeAgents, HashMap.set(agentId, role))).pipe(Effect.transposeOption)),
                                          ),
                                ),
                            ),
                    });
                }),
                withSingleFlight: <A, E, R>(role: AgentRole, effect: Effect.Effect<A, E, R>): Effect.Effect<Option.Option<A>, E, R> =>
                    Effect.uninterruptibleMask((restore) =>
                        Ref.modify(inFlight, (held) => (HashSet.has(held, role) ? ([false, held] as const) : ([true, HashSet.add(held, role)] as const))).pipe(
                            Effect.flatMap((acquired) => (acquired ? restore(effect).pipe(Effect.asSome, Effect.ensuring(Ref.update(inFlight, HashSet.remove(role)))) : Effect.succeedNone)),
                        ),
                    ),
                isInFlight: (role) => inFlight.pipe(Ref.get, Effect.map(HashSet.has(role))),
                markTouched: Ref.set(touchedRef, true),
                wasTouchedThisTurn: Ref.get(touchedRef),
                resetTurn: Ref.set(touchedRef, false),
                recordPromptOrigin: (isOwner, isMidTurn) => (isMidTurn ? (isOwner ? ownerPromptedRef.pipe(Ref.set(true)) : Effect.void).pipe(Effect.asVoid) : Ref.set(ownerPromptedRef, isOwner)),
                consumeOwnerPrompted: Ref.getAndSet(ownerPromptedRef, false),
                resetSession: Effect.all([Ref.set(rootRef, Option.none()), Ref.set(snapshotRef, Option.none()), Ref.set(touchedRef, false), Ref.set(ownerPromptedRef, false), clearSurfaced], { discard: true }),
                hostPid,
            };
        }),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Memories };
