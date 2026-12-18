import { join } from 'node:path';
import { arch, platform } from 'node:process';
import { detectPackageManager, getPackageManagerCommand } from '@nx/devkit';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { BenchGate } from '@rasm/benchmark/gate';
import { Policy } from '@rasm/benchmark/policy';
import { Suite } from '@rasm/benchmark/suite';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, FileSystem, Schema, String, Struct } from 'effect';
import { getBaseRef } from 'nx/src/utils/command-line-utils';
import { run } from '#/executors/run/executor';

// --- [COMPOSITION] ---------------------------------------------------------------------

const bench = executor(
    Schema.Struct({
        ...Struct.omit(run.options.fields, ['benchmark']),
        outputDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Directory relative to the workspace root where benchmark JSON output is written' }),
        ecosystem: executor.defaulted(Schema.NonEmptyString, 'typescript', 'Ecosystem key under the baselines folder (typescript or metadata.host such as adobe)'),
        rounds: executor.defaulted(Schema.Int.check(Schema.isGreaterThan(0)), 3, 'Number of fresh-process Vitest rounds merged into the sample distribution'),
        ...BenchGate.options(Policy.defaults),
        smoke: executor.defaulted(Schema.Boolean, false, 'Runs a single smoke round with BENCH_SMOKE=1 without baseline gating or updates'),
        paired: executor.defaulted(Schema.Boolean, false, 'Alternates merge-base and head rounds in ABBA order and compares the two sides, recording ledger rows and no baseline'),
        pairs: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThanOrEqualTo(6))).annotate({ description: 'Round pairs, at least the statistical minimum computed from measured metric coverage' }),
        baseRef: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Ref whose merge base with HEAD a paired run measures as its base, defaulting to the nx.json base' }),
    }).annotate({ description: 'Runs Vitest 5 benchmarks with raw sample retention, fresh-process round isolation, paired merge-base comparison, and @rasm/benchmark statistical gating' }),
    function* ({ config, projects, attachmentsDir, outputDir, ecosystem, rounds, smoke, paired, pairs, baseRef, __unparsed__, ...gating }, { root, project, targetName = 'bench', nxJsonConfiguration }) {
        const suiteName = NxWorkspace.slug(project.name);
        const gate = yield* BenchGate.open({ root, project: project.data.root, ecosystem, suite: suiteName, diagnostic: smoke || paired, words: __unparsed__, ...(outputDir !== undefined && { artifact: join(root, outputDir, `${suiteName}.json`) }), ...gating });
        yield* paired && (smoke || Array.isReadonlyArrayNonEmpty(__unparsed__)) ? Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'paired benchmarking requires the full measured suite' }, suiteName)) : Effect.void;
        yield* Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const batches = join(yield* fs.makeTempDirectoryScoped({ prefix: 'bench-batches-' }), 'batches.json');
            const id = `${project.name}:${targetName}`;
            const round = Effect.fnUntraced(function* (at: string) {
                const outcome = yield* run.fork({ root: at, words: __unparsed__, maxWorkers: 1, group: [{ id, options: { config, projects, benchmark: true, ...(attachmentsDir !== undefined && { attachmentsDir }) } }] }, { BENCH_SMOKE: smoke ? '1' : '0', BENCH_BATCHES: batches });
                const results = outcome.ok ? outcome.results : yield* BenchmarkError.of({ _tag: 'Refused', detail: outcome.error }, project.name);
                const { benchmarks = [], host } = yield* Effect.fromOption(
                    Array.findFirst(results, ({ task }) => task === id),
                    () => BenchmarkError.of({ _tag: 'Missing', expected: 'Vitest benchmark task result' }, suiteName),
                ).pipe(
                    Effect.map(Struct.get('result')),
                    Effect.filterOrFail(Struct.get('success'), ({ terminalOutput }) => BenchmarkError.of({ _tag: 'Refused', detail: terminalOutput || 'Vitest benchmark failed' }, project.name)),
                );
                return yield* BenchmarkError.decode(Suite, config)({ ecosystem, suite: suiteName, benchmarks, host: { platform, arch, ...host } });
            });
            return yield* paired
                ? Effect.gen(function* () {
                      const manager = detectPackageManager(root);
                      const install = Array.appendAll(String.split(getPackageManagerCommand(manager, root).ciInstall, ' '), manager === 'pnpm' ? ['--offline'] : []);
                      const { tree, sha } = yield* BenchGate.base({ root, ref: baseRef ?? getBaseRef(nxJsonConfiguration), install });
                      return yield* gate.paired({ base: () => round(tree), head: () => round(root), baseCommit: sha, minimum: pairs });
                  })
                : gate.measure(() => round(root), smoke ? 1 : rounds);
        }).pipe(Effect.scoped);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
