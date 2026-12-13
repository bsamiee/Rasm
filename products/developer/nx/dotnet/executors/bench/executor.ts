import { dirname, join, resolve } from 'node:path';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Record, Schema, Struct } from 'effect';
import { decodeBdnFullJson } from '#/executors/bench/decode';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROFILES = {
    default: { diagnostic: false, rhinoArgs: [], hosts: ['dotnet', 'rhino'] },
    smoke: { diagnostic: true, rhinoArgs: ['--job', 'dry'], hosts: ['dotnet', 'rhino'] },
    proxy: { diagnostic: true, rhinoArgs: ['--job', 'short'], hosts: ['dotnet', 'rhino'] },
    analysis: { diagnostic: true, rhinoArgs: [], hosts: ['dotnet'] },
    simd: { diagnostic: true, rhinoArgs: [], hosts: ['dotnet'] },
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const runnable = (benchHost?: string | null) => {
    const ecosystem = benchHost === 'rhino' ? 'rhino' : 'dotnet';
    return { ecosystem, profiles: Record.filter(PROFILES, ({ hosts }) => hosts.some((host) => host === ecosystem)) };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const bench = Object.assign(
    executor(
        Schema.Struct({
            project: Schema.NonEmptyString.annotate({ description: 'MSBuild project file relative to the workspace root' }),
            configuration: Schema.NonEmptyString.annotate({ description: 'Optimized MSBuild configuration the benchmarks build and run in' }),
            frameworks: Schema.NonEmptyArray(Schema.NonEmptyString).annotate({ description: 'MSBuild target frameworks runnable on the current host' }),
            arguments: executor.defaulted(Schema.Array(Schema.NonEmptyString), [], 'BenchmarkDotNet arguments the configuration states through MSBuild NxBenchArguments'),
            suite: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Gated suite name, the project name qualified by MSBuild NxBenchSuite' }),
            outputDir: Schema.NonEmptyString.annotate({ description: 'Directory relative to the workspace root where BenchmarkDotNet artifacts are written' }),
            benchHost: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Optional host runtime declared via MSBuild BenchHost property (metal or rhino)' }),
            profile: executor.defaulted(Schema.Literals(Struct.keys(PROFILES)), 'default', 'BenchmarkDotNet execution profile'),
            noBuild: executor.defaulted(Schema.Boolean, false, 'Skips MSBuild before running benchmark projects'),
            ...BenchGate.options({ alpha: 0.05, minDeltaRatio: 0.05, noiseFloorNs: 50, tailRatio: 0.1, allocTolerance: 0.01, allocToleranceBytes: 64 }),
        }).annotate({
            description: 'Builds and runs BenchmarkDotNet assemblies in an optimized configuration, decodes Full JSON reports, and gates regressions via @rasm/nx/benchmark',
        }),
        function* ({ project, configuration, frameworks, arguments: stated, suite, outputDir, benchHost, profile, noBuild, __unparsed__: words, ...gating }, { root, project: node }) {
            const fs = yield* FileSystem.FileSystem;
            const projectFile = resolve(root, project);
            const artifactsDir = resolve(root, outputDir);
            const { ecosystem, profiles } = runnable(benchHost);
            const { diagnostic, rhinoArgs } = yield* Effect.fromNullishOr(profiles[profile]).pipe(Effect.mapError(() => NxError.of({ _tag: 'Refused', detail: `${profile} profile runs on ${PROFILES[profile].hosts.join(' and ')} benchmarks alone` }, node.name)));
            const suiteName = suite ?? node.name;
            const gate = yield* BenchGate.open({ root, ecosystem, suite: suiteName, diagnostic, words, ...gating });
            yield* fs.makeDirectory(artifactsDir, { recursive: true });
            const output = yield* fs.makeTempDirectory({ directory: artifactsDir, prefix: 'run-' });
            const reports = (yield* Effect.forEach(
                frameworks,
                Effect.fnUntraced(function* (framework) {
                    const folder = join(output, framework);
                    yield* fs.makeDirectory(folder, { recursive: true });
                    const buildArgs = [projectFile, '--configuration', configuration, '--framework', framework];
                    yield* noBuild ? Effect.void : run(['dotnet', 'build', ...buildArgs], { cwd: dirname(projectFile), stdout: 'inherit', stderr: 'inherit' });
                    yield* run(['dotnet', 'run', '--no-build', '--project', ...buildArgs, '--', '--artifacts', folder, '--exporters', 'fulljson', ...stated, ...(ecosystem === 'rhino' ? rhinoArgs : []), ...words], {
                        cwd: dirname(projectFile),
                        env: { ARTIFACTS_DIR: folder, BENCH_PROFILE: profile === 'default' ? (benchHost ?? 'headless') : profile },
                        stdout: 'inherit',
                        stderr: 'inherit',
                    });
                    const files = yield* fs.glob('**/*-report-full.json', { root: folder }).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: `${folder}/**/*-report-full.json` }, node.name)));
                    return yield* Effect.forEach(files.toSorted(), (rel) => fs.readFileString(join(folder, rel)).pipe(Effect.map((text) => ({ file: join(folder, rel), text, ...(frameworks.length > 1 && { framework }) }))));
                }),
            )).flat();
            yield* decodeBdnFullJson(reports, { ecosystem, suiteName, includeJob: profile === 'simd' }).pipe(Effect.flatMap(gate.check));
        },
    ),
    { runnable },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
