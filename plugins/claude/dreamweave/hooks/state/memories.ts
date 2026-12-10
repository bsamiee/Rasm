import type { HarnessError } from '@rasm/claude-harness/errors';
import { Engine } from '@rasm/claude-harness/session/engine';
import { Store } from '@rasm/claude-harness/session/store';
import { run } from '@rasm/process/child/run';
import { Array, Context, Duration, Effect, Equivalence, FileSystem, HashMap, HashSet, Layer, Match, Option, Path, type PlatformError, Record, Ref, Result, Schema, Semaphore, Struct } from 'effect';
import { ChildProcessSpawner } from 'effect/process';

// --- [TYPES] ---------------------------------------------------------------------------

type AgentRole = 'fork' | 'dream';
type IndexOutcome = { readonly failed: boolean; readonly report: string };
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

// --- [MODELS] --------------------------------------------------------------------------

class SkillEntry extends Schema.Opaque<SkillEntry>()(Schema.Struct({ name: Schema.NonEmptyString, text: Schema.String })) {}
const SkillCache = Schema.Array(SkillEntry);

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
        readonly reindex: (folder: string, options: { readonly source: 'manual' | AgentRole }) => Effect.Effect<IndexOutcome, PlatformError.PlatformError>;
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
    static readonly changedStems = (before: Record.ReadonlyRecord<string, string>, after: Record.ReadonlyRecord<string, string>): readonly string[] =>
        Array.dedupe([...Record.keys(before), ...Record.keys(after)])
            .filter((name) => name !== Memories.indexName && before[name] !== after[name])
            .map((name) => name.slice(0, -3));
    static readonly layer = Layer.effect(
        this,
        Effect.gen(function* () {
            const [engine, store, fs, path, spawner] = yield* Effect.all([Engine, Store, FileSystem.FileSystem, Path.Path, ChildProcessSpawner.ChildProcessSpawner]);
            const [lock, rootRef, snapshotRef, pythonRef, activeAgents, inFlight, touchedRef, ownerPromptedRef, pidRef, surfacedRef] = yield* Effect.all([
                Semaphore.make(1),
                Ref.make(Option.none<string>()),
                Ref.make(Option.none<{ readonly folder: string; readonly entries: Record.ReadonlyRecord<string, string> }>()),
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
            const projectRootKey = Effect.all([engine.repo, engine.root]).pipe(
                Effect.map(([repo, fallback]) => `root:${Option.match(repo, { onSome: Struct.get('root'), onNone: () => fallback })}`),
            );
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
            const syncPython = Effect.gen(function* () {
                yield* run(['uv', 'sync', '--locked', '--script', scriptPath], { within: Duration.minutes(2) }).pipe(provideSpawner);
                const found = yield* run(['uv', 'python', 'find', '--script', scriptPath], { within: Duration.seconds(30) }).pipe(provideSpawner);
                const resolved = found.stdout.trim();
                yield* Ref.set(pythonRef, Option.some(resolved));
                return resolved;
            });
            const getPython = pythonRef.pipe(Ref.get, Effect.flatMap(Option.match({ onSome: Effect.succeed, onNone: () => syncPython })));
            const runAndRefresh = Effect.fnUntraced(function* (folder: string, args: readonly string[]) {
                const outcome = yield* Effect.gen(function* () {
                    const [CLAUDE_CODE_SESSION_ID, python] = yield* Effect.all([engine.id, getPython]);
                    const invoke = (interpreter: string) => run([interpreter, '-X', 'lazy_imports=all', scriptPath, ...args], { env: { CLAUDE_CODE_SESSION_ID }, within: Duration.minutes(2) }).pipe(provideSpawner);
                    return yield* invoke(python).pipe(
                        Effect.catchIf(
                            (error) => (error._tag === 'PlatformError' && error.reason._tag === 'NotFound') || (error._tag === 'ExitError' && error.stderr.includes('ModuleNotFoundError')),
                            () => Ref.set(pythonRef, Option.none()).pipe(Effect.andThen(syncPython), Effect.flatMap(invoke)),
                        ),
                        Effect.map(({ stdout }): IndexOutcome => ({ failed: false, report: stdout.trim() })),
                        Effect.catchTag('ExitError', ({ stdout, stderr }) => Effect.succeed<IndexOutcome>({ failed: true, report: stdout.trim() === '' ? stderr.trim() : stdout.trim() })),
                    );
                }).pipe(
                    Effect.catch((error) => Effect.logWarning('index.py failed', error).pipe(Effect.as<IndexOutcome>({ failed: true, report: `index.py did not run: ${error.message}` }))),
                    Semaphore.withPermit(lock),
                );
                yield* listSnapshot(folder).pipe(
                    Effect.flatMap((entries) => Ref.set(snapshotRef, Option.some({ folder, entries }))),
                    Effect.when(Effect.succeed(!outcome.failed)),
                );
                yield* engine.invalidate('prompt.context');
                return outcome;
            });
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
                    yield* listSnapshot(folder).pipe(
                        Effect.flatMap((entries) => Ref.set(snapshotRef, Option.some({ folder, entries }))),
                        Effect.when(Effect.succeed(!Option.exists(held, (snap) => snap.folder === folder))),
                    );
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
                reindex: (folder, { source }) => runAndRefresh(folder, ['--source', source, folder]),
                undoDream: (folder) => runAndRefresh(folder, ['--undo', folder]),
                saveSkill: (name, text) =>
                    Effect.when(
                        store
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
                            .pipe(Effect.ignore({ log: 'Warn', message: 'skill cache not stored' }), Effect.annotateLogs({ skill: name })),
                        Effect.succeed(name !== '' && byteLength(text) <= SKILL_LIMITS.bytes),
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
                    yield* Effect.when(
                        Effect.all(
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
                        ),
                        Effect.succeed(Array.isReadonlyArrayNonEmpty(matched)),
                    );
                }),
                recallStats: (folder) => store.get(`recall:${folder}`, RecallStats).pipe(Effect.map(Option.getOrElse(() => RecallStats.make({ total: 0, counts: {} })))),
                markLoadedFile: (folder, name) =>
                    engine.files.stat(path.join(folder, name), { resolve: true }).pipe(
                        Effect.flatMap((target) =>
                            surfacedRef.pipe(
                                Ref.update((held) => ({ ...held, loaded: HashMap.set(held.loaded, name.slice(0, -3), { size: target.size, mtimeMs: target.mtimeMs }) })),
                                Effect.when(Effect.succeed(target.kind === 'file')),
                            ),
                        ),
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
                recordPromptOrigin: (isOwner, isMidTurn) => (isMidTurn ? ownerPromptedRef.pipe(Ref.set(true), Effect.when(Effect.succeed(isOwner)), Effect.asVoid) : Ref.set(ownerPromptedRef, isOwner)),
                consumeOwnerPrompted: Ref.getAndSet(ownerPromptedRef, false),
                resetSession: Effect.all([Ref.set(rootRef, Option.none()), Ref.set(snapshotRef, Option.none()), Ref.set(touchedRef, false), Ref.set(ownerPromptedRef, false), clearSurfaced], { discard: true }),
                hostPid,
            };
        }),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Memories };
