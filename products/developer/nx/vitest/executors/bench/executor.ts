import { join } from 'node:path';
import { arch, platform } from 'node:process';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, FileSystem, Option, Schema, Struct } from 'effect';
import { Artifacts } from '#/executors/bench/artifacts';
import { Request } from '#/executors/run/request';

// --- [COMPOSITION] ---------------------------------------------------------------------

const bench = executor(
    Schema.Struct({
        ...Struct.omit(Request.fields.group.value.fields.options.fields, ['benchmark']),
        outputDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Directory relative to the workspace root where benchmark JSON output is written' }),
        suiteArtifactsDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Dedicated directory of provider-written Suite JSON artifacts, cleared before each round and checked against measured task coverage' }),
        ecosystem: executor.defaulted(Schema.NonEmptyString, 'typescript', 'Ecosystem key under baselinesDir (typescript or metadata.host such as adobe)'),
        rounds: executor.defaulted(Schema.Int.check(Schema.isGreaterThan(0)), 3, 'Number of fresh-process Vitest rounds merged into the sample distribution'),
        ...BenchGate.options({ alpha: 0.05, minDeltaRatio: 0.05, noiseFloorNs: 500, tailRatio: 0.1, allocTolerance: 0.05 }),
        smoke: executor.defaulted(Schema.Boolean, false, 'Runs a single smoke round with BENCH_SMOKE=1 without baseline gating or updates'),
        paired: executor.defaulted(Schema.Boolean, false, 'Alternates merge-base and head rounds in ABBA order and compares the two sides, recording ledger rows and no baseline'),
        pairs: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThanOrEqualTo(6))).annotate({ description: 'Round pairs, at least the statistical minimum computed from measured metric coverage' }),
        baseRef: executor.defaulted(Schema.NonEmptyString, 'origin/main', 'Ref whose merge base with HEAD a paired run measures as its base'),
    }).annotate({
        description: 'Runs Vitest 5 benchmarks with raw sample retention, fresh-process round isolation, paired merge-base comparison, and @rasm/nx/benchmark statistical gating',
    }),
    function* ({ config, projects, attachmentsDir, outputDir, suiteArtifactsDir, ecosystem, rounds, smoke, paired, pairs, baseRef, __unparsed__: words, ...gating }, { root, project, targetName = 'bench' }) {
        const suiteName = NxWorkspace.slug(project.name);
        const gate = yield* BenchGate.open({ root, ecosystem, suite: suiteName, diagnostic: smoke || paired, words, ...(outputDir !== undefined && { artifact: join(root, outputDir, `${suiteName}.json`) }), ...gating });
        yield* paired && (smoke || Array.isReadonlyArrayNonEmpty(words)) ? Effect.fail(NxError.of({ _tag: 'Refused', detail: 'paired benchmarking requires the full measured suite' }, suiteName)) : Effect.void;
        const artifactDirectory = Option.fromUndefinedOr(suiteArtifactsDir).pipe(Option.map((dir) => join(root, dir)));
        yield* Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const batches = join(yield* fs.makeTempDirectoryScoped({ prefix: 'bench-batches-' }), 'batches.json');
            const id = `${project.name}:${targetName}`;
            const round = Effect.fnUntraced(function* (at: string, commit?: string) {
                yield* artifactDirectory.pipe(Option.map(Artifacts.clear), Effect.transposeOption);
                const outcome = yield* Request.fork(Request.make({ root: at, words, maxWorkers: 1, benchmarkArtifacts: Option.isSome(artifactDirectory), group: [{ id, options: { config, projects, benchmark: true, ...(attachmentsDir !== undefined && { attachmentsDir }) } }] }), {
                    BENCH_SMOKE: smoke ? '1' : '0',
                    BENCH_BATCHES: batches,
                });
                const results = outcome.ok ? outcome.results : yield* NxError.of({ _tag: 'Refused', detail: outcome.error }, project.name);
                const { benchmarks = [], host } = yield* Effect.fromOption(
                    Array.findFirst(results, ({ task }) => task === id),
                    () => NxError.of({ _tag: 'Missing', expected: 'Vitest benchmark task result' }, suiteName),
                ).pipe(
                    Effect.map(Struct.get('result')),
                    Effect.filterOrFail(Struct.get('success'), ({ terminalOutput }) => NxError.of({ _tag: 'Refused', detail: terminalOutput || 'Vitest benchmark failed' }, project.name)),
                );
                const captured = yield* Option.match(artifactDirectory, {
                    onNone: () => Effect.succeed({ benchmarks, ...(host !== undefined && { host }) }),
                    onSome: (dir) => Artifacts.capture(dir, { ecosystem, suite: suiteName, measured: benchmarks }),
                });
                return yield* NxWorkspace.decode(Suite, config)({ ecosystem, suite: suiteName, benchmarks: captured.benchmarks, host: { platform, arch, ...host, ...captured.host, ...(commit !== undefined && { commit }) } });
            });
            return yield* paired
                ? Effect.gen(function* () {
                      const { tree, sha } = yield* BenchGate.base({ root, ref: baseRef, install: ['pnpm', 'install', '--frozen-lockfile', '--offline'] });
                      const pair = (index: number) => (index % 2 === 0 ? Effect.all([round(tree, sha), round(root)]) : Effect.map(Effect.all([round(root), round(tree, sha)]), ([head, base]) => [base, head] as const));
                      const first = yield* pair(0);
                      const required = gate.required(first[1], 'paired');
                      const count = pairs ?? required;
                      yield* count >= required && required > 0 ? Effect.void : Effect.fail(NxError.of({ _tag: 'Refused', detail: `paired suite requires ${required || 'at least one timed case'} pairs for its measured metrics` }, suiteName));
                      const measured = Array.make(first, ...(yield* Effect.forEach(Array.makeBy(count, (index) => index).slice(1), pair)));
                      const [baseline, candidate] = yield* Effect.all([Suite.merge(Array.map(measured, ([base]) => base)), Suite.merge(Array.map(measured, ([, head]) => head))]);
                      yield* gate.compare(baseline, candidate);
                  })
                : gate.measure(() => round(root), smoke ? 1 : rounds);
        }).pipe(Effect.scoped);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
