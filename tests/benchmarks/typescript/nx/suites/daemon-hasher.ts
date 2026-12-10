import { join, posix } from 'node:path';
import { Sample } from '@rasm/nx/benchmark/sample';
import { trend } from '@rasm/nx/benchmark/trend';
import { NxError } from '@rasm/nx/errors';
import { benchmarkDigest } from '@rasm/testing/nx/digest';
import { GraphSession } from '@rasm/testing/nx/graph-session';
import { Array, Clock, Effect, FileSystem, Number, Order, Record, Ref, Schema, Struct } from 'effect';
import { hashFile, ProcessMetricsCollector, WorkspaceContext } from 'nx/src/native';
import type { BenchmarkEntry } from '#/benchmark-entry';
import type { Context } from '#/context';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LEAF = 'libs/typescript/data/format';

// --- [MODELS] --------------------------------------------------------------------------

const Hashes = Schema.NonEmptyArray(Schema.NonEmptyString);
const Rss = Schema.Finite.check(Schema.isGreaterThan(0));
const FileMap = Schema.fromJsonString(Schema.Struct({ fileMap: Schema.Struct({ projectFileMap: Schema.Record(Schema.String, Schema.Array(Schema.Struct({ file: Schema.NonEmptyString, hash: Schema.NonEmptyString }))) }) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const timeHashGlobs = Effect.fnUntraced(function* (workspace: WorkspaceContext, globs: string[], iterations: number) {
    const files = workspace.glob(globs);
    yield* Effect.filterOrFail(Effect.succeed(files), Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: 'files matching benchmark glob' }, globs.join(',')));
    yield* Effect.sync(() => workspace.hashFilesMatchingGlobs([globs]));
    const samples = yield* Effect.forEach(
        Array.makeBy(iterations, (index) => index),
        Effect.fnUntraced(function* () {
            const started = yield* Clock.monotonicTimeNanos;
            const hashes = yield* Effect.sync(() => workspace.hashFilesMatchingGlobs([globs]));
            const ended = yield* Clock.monotonicTimeNanos;
            const decoded = yield* Schema.decodeUnknownEffect(Hashes)(hashes);
            return { durationMs: globalThis.Number(ended - started) / 1_000_000, digest: benchmarkDigest(decoded.join('\n')) };
        }),
    );
    const nonempty = yield* Effect.filterOrFail(Effect.succeed(samples), Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: 'native hash samples' }, globs.join(',')));
    const { digest } = Array.headNonEmpty(nonempty);
    yield* Effect.filterOrFail(
        Effect.succeed(nonempty),
        (rows) => rows.every((row) => row.digest === digest),
        () => NxError.of({ _tag: 'Refused', detail: 'unchanged files produced different digests' }, globs.join(',')),
    );
    return { durations: Array.map(nonempty, Struct.get('durationMs')), digest, fileCount: files.length };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const daemonHasherSuite = {
    name: 'daemon',
    run: Effect.fnUntraced(function* ({ workspaceRoot, mode, graph }: Context) {
        const fs = yield* FileSystem.FileSystem;
        const cacheDir = yield* fs.makeTempDirectoryScoped({ prefix: 'nx-bench-native-hasher-' });
        const workspace = yield* Effect.acquireRelease(
            Effect.sync(() => new WorkspaceContext(workspaceRoot, cacheDir)),
            (context) => Effect.sync(() => context.stopWatching()),
        );
        yield* Effect.promise(() => Promise.resolve(workspace.ready()));
        const editCount = mode === 'smoke' ? 3 : 10;
        const hashIters = mode === 'smoke' ? 1 : 8;
        const [leafHash, fullHash] = yield* Effect.all([timeHashGlobs(workspace, [`${LEAF}/**/*.ts`], hashIters), timeHashGlobs(workspace, ['**/*'], hashIters)]);
        yield* Effect.filterOrFail(
            Effect.succeed(fullHash.fileCount),
            (count) => count > leafHash.fileCount,
            (count) => NxError.of({ _tag: 'Mismatch', field: 'full workspace file count', expected: `>${leafHash.fileCount}`, actual: `${count}` }, 'native hasher'),
        );
        const separation = Sample.of(leafHash.durations).compare(Sample.of(fullHash.durations));
        yield* Effect.filterOrFail(
            Effect.succeed(separation),
            ({ pValue, shift }) => pValue < 0.01 && shift > 0,
            () => NxError.of({ _tag: 'Refused', detail: `full-workspace and leaf hash regimes did not separate (p=${separation.pValue}, shift=${separation.shift})` }, 'native hasher'),
        ).pipe(Effect.when(Effect.succeed(mode !== 'smoke')));
        const session = yield* GraphSession.open('true');
        const expected = Array.sort(Record.keys(graph.nodes), Order.String);
        const leafProject = yield* Effect.fromOption(Array.findFirst(Record.values(graph.nodes), ({ data }) => data.root === LEAF)).pipe(Effect.mapError(NxError.from({ _tag: 'Missing', expected: 'format leaf project' }, LEAF)));
        const probe = posix.join(leafProject.data.root, 'daemon-benchmark-probe.ts');
        const probePath = join(workspaceRoot, probe);
        const initial = 'export const daemonProbe = 0;\n';
        const held = yield* Ref.make(initial);
        yield* Effect.acquireRelease(fs.writeFileString(probePath, initial, { flag: 'wx' }), () =>
            Effect.gen(function* () {
                const written = yield* Ref.get(held);
                const current = yield* fs.readFileString(probePath);
                yield* Effect.filterOrFail(
                    Effect.succeed(current),
                    (text) => text === written,
                    () => NxError.of({ _tag: 'Refused', detail: 'benchmark probe changed externally; refusing to remove user data' }, probePath),
                );
                yield* fs.remove(probePath);
            }).pipe(Effect.orDie),
        );
        const primed = yield* session.showProjects();
        yield* GraphSession.verifyProjects(expected)(primed.stdout);
        const pid = yield* session.daemonPid();
        const editResults = yield* Effect.forEach(
            Array.makeBy(editCount, Number.increment),
            Effect.fnUntraced(function* (step) {
                const next = `export const daemonProbe = ${step};\n`;
                const prior = yield* Ref.get(held);
                yield* fs.readFileString(probePath).pipe(
                    Effect.filterOrFail(
                        (current) => current === prior,
                        () => NxError.of({ _tag: 'Refused', detail: 'benchmark probe changed externally; refusing to overwrite user data' }, probePath),
                    ),
                );
                const started = yield* Clock.monotonicTimeNanos;
                yield* fs.writeFileString(probePath, next).pipe(Effect.andThen(Ref.set(held, next)), Effect.uninterruptible);
                const output = yield* session.showProjects();
                const ended = yield* Clock.monotonicTimeNanos;
                const digest = yield* GraphSession.verifyProjects(expected)(output.stdout);
                const observed = yield* session.daemonPid();
                yield* Effect.filterOrFail(
                    Effect.succeed(observed),
                    (actual) => actual === pid,
                    (actual) => NxError.of({ _tag: 'Mismatch', field: 'daemon PID', expected: `${pid}`, actual: `${actual}` }, 'incremental edit'),
                );
                const { fileMap } = yield* fs.readFileString(join(session.NX_WORKSPACE_DATA_DIRECTORY, 'file-map.json')).pipe(Effect.flatMap(Schema.decodeEffect(FileMap)));
                const cached = yield* Effect.fromOption(Array.findFirst(fileMap.projectFileMap[leafProject.name] ?? [], ({ file }) => file === probe)).pipe(Effect.mapError(NxError.from({ _tag: 'Missing', expected: 'edited file in daemon project file map' }, probe)));
                const actualHash = yield* Effect.sync(() => hashFile(probePath));
                yield* Effect.filterOrFail(
                    Effect.succeed(cached.hash),
                    (hash) => hash === actualHash,
                    (hash) => NxError.of({ _tag: 'Mismatch', field: 'edited file hash', expected: actualHash ?? 'valid native file hash', actual: hash }, probe),
                );
                return {
                    fileHash: cached.hash,
                    durationS: globalThis.Number(ended - started) / 1_000_000_000,
                    rssBytes: yield* Effect.callback<number | undefined, Error>((resume) => {
                        const collector = new ProcessMetricsCollector();
                        collector.registerDaemonProcess(pid);
                        collector.subscribe((err, update) => {
                            collector.stopCollection();
                            resume(err === null ? Effect.succeed(update.processes.find((entry) => entry.pid === pid)?.memory) : Effect.fail(err));
                        });
                        collector.startCollection();
                        return Effect.sync(() => {
                            collector.stopCollection();
                        });
                    }).pipe(Effect.timeout('5 seconds'), Effect.flatMap(Schema.decodeUnknownEffect(Rss)), Effect.mapError(NxError.from({ _tag: 'Missing', expected: `positive resident bytes for daemon PID ${pid}` }, 'daemon RSS'))),
                    digest,
                };
            }),
        );

        const { workers, zombies } = yield* session.reset();
        yield* Effect.when(NxError.of({ _tag: 'Missing', expected: 'live isolated plugin workers before daemon reset' }, 'daemon'), Effect.succeed(workers === 0));
        yield* Effect.when(NxError.of({ _tag: 'Mismatch', field: 'unique edited content hashes', expected: `${editCount}`, actual: `${Array.dedupe(editResults.map(Struct.get('fileHash'))).length}` }, probe), Effect.succeed(Array.dedupe(editResults.map(Struct.get('fileHash'))).length !== editCount));
        const steadyEdits = yield* Array.match(editResults.slice(1), { onEmpty: () => Effect.fail(NxError.of({ _tag: 'Missing', expected: 'steady-state edit measurements' }, 'daemon')), onNonEmpty: Effect.succeed });
        const rssSeries = steadyEdits.map(Struct.get('rssBytes'));
        const rssSlope = trend(rssSeries).theilSenSlope;
        yield* Effect.when(NxError.of({ _tag: 'Refused', detail: 'daemon RSS grows across steady-state edits', findings: [`Theil-Sen slope: ${rssSlope} bytes/edit`] }, 'daemon'), Effect.succeed(rssSlope > 0));
        const benchmarks: readonly BenchmarkEntry[] = [
            {
                name: 'daemon:incremental-edit',
                digest: Array.headNonEmpty(steadyEdits).digest,
                metrics: {
                    wall_clock: { samples: Array.map(steadyEdits, Struct.get('durationS')), unit: 's', budget: 'latency' },
                    daemon_rss_slope_bytes_per_edit: { samples: [rssSlope], unit: 'bytes', budget: 'ceiling' },
                    zombie_plugin_workers: { samples: [zombies], budget: 'zero-tolerance' },
                },
            },
            {
                name: 'hasher:leaf-project-glob',
                digest: leafHash.digest,
                metrics: { hash_ms: { samples: leafHash.durations, unit: 'ms', budget: 'latency' } },
            },
            {
                name: 'hasher:full-workspace-glob',
                digest: fullHash.digest,
                metrics: { hash_ms: { samples: fullHash.durations, unit: 'ms', budget: 'latency' } },
            },
        ];
        return { benchmarks, details: { editCount, rssSeries, rssSlope, workersBeforeReset: workers, zombieWorkers: zombies, leafFiles: leafHash.fileCount, workspaceFiles: fullHash.fileCount, separation } };
    }, Effect.scoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { daemonHasherSuite };
