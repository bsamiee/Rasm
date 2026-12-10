import { dirname, join, resolve } from 'node:path';
import { arch, platform } from 'node:process';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Policy } from '@rasm/nx/benchmark/policy';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, DateTime, Effect, FileSystem, Option, Schema, Struct } from 'effect';
import { decodeBdnFullJson } from '#/executors/bench/decode';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROFILES = {
    default: { diagnostic: false, configuration: 'Release', rhinoArgs: [] },
    smoke: { diagnostic: true, configuration: 'Release', rhinoArgs: ['--job', 'dry'] },
    proxy: { diagnostic: true, configuration: 'Release', rhinoArgs: ['--job', 'short'] },
    analysis: { diagnostic: true, configuration: 'Release', rhinoArgs: [] },
    simd: { diagnostic: true, configuration: 'Release', rhinoArgs: [] },
    headless: { diagnostic: false, configuration: 'Headless', rhinoArgs: [] },
    interface: { diagnostic: false, configuration: 'Interface', rhinoArgs: ['--anyCategories', 'Interface'] },
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const bench = executor(
    Schema.Struct({
        project: Schema.NonEmptyString.annotate({ description: 'MSBuild project file relative to the workspace root' }),
        frameworks: Schema.NonEmptyArray(Schema.NonEmptyString).annotate({ description: 'MSBuild target frameworks runnable on the current host' }),
        outputDir: Schema.NonEmptyString.annotate({ description: 'Directory relative to the workspace root where BenchmarkDotNet artifacts are written' }),
        baselinesDir: executor.defaulted(Schema.NonEmptyString, 'tests/benchmarks/baselines', 'Directory relative to the workspace root holding committed baseline JSON files'),
        ecosystem: executor.defaulted(Schema.NonEmptyString, 'dotnet', 'Ecosystem folder under baselinesDir (dotnet or rhino)'),
        benchHost: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Optional host runtime declared via MSBuild BenchHost property (metal or rhino)' }),
        profile: executor.defaulted(Schema.Literals(Struct.keys(PROFILES)), 'default', 'BenchmarkDotNet execution profile'),
        noBuild: executor.defaulted(Schema.Boolean, false, 'Skips MSBuild before running benchmark projects'),
        ledgerPath: executor.defaulted(Schema.NonEmptyString, 'tests/benchmarks/ledger/decision.tsv', 'TSV ledger file relative to the workspace root recording benchmark comparisons'),
        alpha: executor.defaulted(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })), 0.05, 'Two-sided Mann-Whitney U-test significance level'),
        minDeltaRatio: executor.defaulted(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 0.05, 'Minimum relative median regression ratio for timing metrics'),
        noiseFloorNs: executor.defaulted(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 50, 'Absolute nanosecond noise floor below which latency shifts are ignored'),
        tailRatio: executor.defaulted(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 0.1, 'Maximum tolerated P90 tail latency regression ratio'),
        allocTolerance: executor.defaulted(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 0.01, 'Relative ceiling tolerance for allocation metrics'),
        allocToleranceBytes: executor.defaulted(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 64, 'Absolute byte ceiling tolerance for allocation metrics'),
        updateBaseline: executor.defaulted(Schema.Boolean, false, 'Writes candidate baseline through git show HEAD: ratchet validation when no regression is detected'),
        forceBaselineReset: executor.defaulted(Schema.Boolean, false, 'Overrides ratchet validation during baseline updates'),
    }).annotate({
        description: 'Builds and runs Release BenchmarkDotNet assemblies, decodes Full JSON reports, and gates regressions via @rasm/nx/benchmark',
    }),
    function* ({ project, frameworks, outputDir, baselinesDir, ecosystem, benchHost, profile, noBuild, ledgerPath, alpha, minDeltaRatio, noiseFloorNs, tailRatio, allocTolerance, allocToleranceBytes, updateBaseline, forceBaselineReset, __unparsed__: words }, { root, project: node }) {
        const fs = yield* FileSystem.FileSystem;
        const projectFile = resolve(root, project);
        const artifactsDir = resolve(root, outputDir);
        const { diagnostic, configuration, rhinoArgs } = PROFILES[profile];
        yield* NxError.of({ _tag: 'Refused', detail: 'benchmark baseline gates require the complete canonical run without forwarded arguments' }, node.name).pipe(Effect.when(Effect.succeed(!diagnostic && Array.isReadonlyArrayNonEmpty(words))));
        yield* NxError.of({ _tag: 'Refused', detail: 'Diagnostic profiles cannot update canonical baselines' }, node.name).pipe(Effect.when(Effect.succeed(diagnostic && updateBaseline)));
        yield* NxError.of({ _tag: 'Refused', detail: 'Headless and Interface configurations belong to the Rhino MSBuild host' }, node.name).pipe(Effect.when(Effect.succeed(benchHost !== 'rhino' && (profile === 'headless' || profile === 'interface'))));
        yield* NxError.of({ _tag: 'Refused', detail: 'Rhino uses its MSBuild host configuration, without the headless disassembly or SIMD jobs' }, node.name).pipe(Effect.when(Effect.succeed(benchHost === 'rhino' && (profile === 'analysis' || profile === 'simd'))));
        yield* fs.makeDirectory(artifactsDir, { recursive: true });
        const output = yield* fs.makeTempDirectory({ directory: artifactsDir, prefix: 'run-' });
        const reports = (yield* Effect.forEach(
            frameworks,
            Effect.fnUntraced(function* (framework) {
                const folder = join(output, framework);
                yield* fs.makeDirectory(folder, { recursive: true });
                const buildArgs = [projectFile, '--configuration', configuration, '--framework', framework];
                yield* run(['dotnet', 'build', ...buildArgs, '-warnAsError'], { cwd: dirname(projectFile), stdout: 'inherit', stderr: 'inherit' }).pipe(Effect.when(Effect.succeed(!noBuild)));
                yield* run(['dotnet', 'run', '--no-build', '--project', ...buildArgs, '--', '--artifacts', folder, '--exporters', 'fulljson', ...(benchHost === 'rhino' ? rhinoArgs : []), ...words], {
                    cwd: dirname(projectFile),
                    env: { ARTIFACTS_DIR: folder, BENCH_PROFILE: profile === 'default' ? (benchHost ?? 'headless') : profile },
                    stdout: 'inherit',
                    stderr: 'inherit',
                });
                const files = yield* fs.glob('**/*-report-full.json', { root: folder }).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: `${folder}/**/*-report-full.json` }, node.name)));
                return yield* Effect.forEach(files.toSorted(), (rel) => fs.readFileString(join(folder, rel)).pipe(Effect.map((text) => ({ file: join(folder, rel), text, ...(frameworks.length > 1 && { framework }) }))));
            }),
        )).flat();
        const suiteName = profile === 'interface' ? `${node.name}.Interface` : node.name;
        const decoded = yield* decodeBdnFullJson(reports, { ecosystem, suiteName, includeJob: profile === 'simd', expectedConfiguration: configuration });
        yield* Array.match(decoded.erroredEntries(), {
            onEmpty: Option.none<Array.NonEmptyArray<string>>,
            onNonEmpty: (failures) => Option.some(Array.map(failures, ({ benchmark, message }) => `${benchmark}: ${message}`)),
        }).pipe(
            Option.map((findings) => NxError.of({ _tag: 'Refused', detail: 'BenchmarkDotNet reported execution errors', findings }, suiteName)),
            Effect.transposeOption,
        );
        yield* Effect.filterOrFail(Effect.succeed(decoded.benchmarks), Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: 'BenchmarkDotNet benchmark entries' }, suiteName));
        const policy = new Policy({ alpha, minDeltaRatio, noiseFloorNs, tailRatio, allocTolerance, allocToleranceBytes });
        yield* Effect.when(
            Effect.gen(function* () {
                const baselineFile = Suite.resolvePath({ directory: join(root, baselinesDir), ecosystem, suite: suiteName });
                const timestamp = DateTime.formatIso(yield* DateTime.now);
                const commit = yield* run(['git', 'rev-parse', 'HEAD'], { cwd: root }).pipe(
                    Effect.map(({ stdout }) => stdout.trim()),
                    Effect.orElseSucceed(() => ''),
                );
                const candidate = new Suite({ ...decoded, host: { platform, arch, ...decoded.host, ...(commit.length > 0 && { commit }), capturedAt: timestamp } });
                yield* BenchGate.run({ root, policy, baselineFile, candidate, ledgerPath, updateBaseline, forceBaselineReset });
            }),
            Effect.succeed(!diagnostic),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
