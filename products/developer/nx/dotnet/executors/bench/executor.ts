import { dirname, join, resolve } from 'node:path';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Result, Schema, Struct } from 'effect';
import { decodeBdnFullJson } from '#/executors/bench/decode';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REFUSED = { dotnet: 'Headless and Interface configurations belong to the Rhino MSBuild host', rhino: 'Rhino uses its MSBuild host configuration, without the headless disassembly or SIMD jobs' } as const;
const PROFILES = {
    default: { diagnostic: false, configuration: 'Release', rhinoArgs: [], hosts: ['dotnet', 'rhino'] },
    smoke: { diagnostic: true, configuration: 'Release', rhinoArgs: ['--job', 'dry'], hosts: ['dotnet', 'rhino'] },
    proxy: { diagnostic: true, configuration: 'Release', rhinoArgs: ['--job', 'short'], hosts: ['dotnet', 'rhino'] },
    analysis: { diagnostic: true, configuration: 'Release', rhinoArgs: [], hosts: ['dotnet'] },
    simd: { diagnostic: true, configuration: 'Release', rhinoArgs: [], hosts: ['dotnet'] },
    headless: { diagnostic: false, configuration: 'Headless', rhinoArgs: [], hosts: ['rhino'] },
    interface: { diagnostic: false, configuration: 'Interface', rhinoArgs: ['--anyCategories', 'Interface'], hosts: ['rhino'] },
} as const satisfies Record<string, { readonly hosts: readonly (keyof typeof REFUSED)[] }>;

// --- [COMPOSITION] ---------------------------------------------------------------------

const bench = executor(
    Schema.Struct({
        project: Schema.NonEmptyString.annotate({ description: 'MSBuild project file relative to the workspace root' }),
        frameworks: Schema.NonEmptyArray(Schema.NonEmptyString).annotate({ description: 'MSBuild target frameworks runnable on the current host' }),
        outputDir: Schema.NonEmptyString.annotate({ description: 'Directory relative to the workspace root where BenchmarkDotNet artifacts are written' }),
        benchHost: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Optional host runtime declared via MSBuild BenchHost property (metal or rhino)' }),
        profile: executor.defaulted(Schema.Literals(Struct.keys(PROFILES)), 'default', 'BenchmarkDotNet execution profile'),
        noBuild: executor.defaulted(Schema.Boolean, false, 'Skips MSBuild before running benchmark projects'),
        ...BenchGate.options({ alpha: 0.05, minDeltaRatio: 0.05, noiseFloorNs: 50, tailRatio: 0.1, allocTolerance: 0.01, allocToleranceBytes: 64 }),
    }).annotate({
        description: 'Builds and runs Release BenchmarkDotNet assemblies, decodes Full JSON reports, and gates regressions via @rasm/nx/benchmark',
    }),
    function* ({ project, frameworks, outputDir, benchHost, profile, noBuild, __unparsed__: words, ...gating }, { root, project: node }) {
        const fs = yield* FileSystem.FileSystem;
        const projectFile = resolve(root, project);
        const artifactsDir = resolve(root, outputDir);
        const ecosystem = benchHost === 'rhino' ? 'rhino' : 'dotnet';
        const { diagnostic, configuration, rhinoArgs } = yield* Result.liftPredicate(
            PROFILES[profile],
            ({ hosts }) => hosts.some((host) => host === ecosystem),
            () => NxError.of({ _tag: 'Refused', detail: REFUSED[ecosystem] }, node.name),
        );
        const suiteName = profile === 'interface' ? `${node.name}.Interface` : node.name;
        const gate = yield* BenchGate.open({ root, ecosystem, suite: suiteName, diagnostic, words, ...gating });
        yield* fs.makeDirectory(artifactsDir, { recursive: true });
        const output = yield* fs.makeTempDirectory({ directory: artifactsDir, prefix: 'run-' });
        const reports = (yield* Effect.forEach(
            frameworks,
            Effect.fnUntraced(function* (framework) {
                const folder = join(output, framework);
                yield* fs.makeDirectory(folder, { recursive: true });
                const buildArgs = [projectFile, '--configuration', configuration, '--framework', framework];
                yield* noBuild ? Effect.void : run(['dotnet', 'build', ...buildArgs, '-warnAsError'], { cwd: dirname(projectFile), stdout: 'inherit', stderr: 'inherit' });
                yield* run(['dotnet', 'run', '--no-build', '--project', ...buildArgs, '--', '--artifacts', folder, '--exporters', 'fulljson', ...(ecosystem === 'rhino' ? rhinoArgs : []), ...words], {
                    cwd: dirname(projectFile),
                    env: { ARTIFACTS_DIR: folder, BENCH_PROFILE: profile === 'default' ? (benchHost ?? 'headless') : profile },
                    stdout: 'inherit',
                    stderr: 'inherit',
                });
                const files = yield* fs.glob('**/*-report-full.json', { root: folder }).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: `${folder}/**/*-report-full.json` }, node.name)));
                return yield* Effect.forEach(files.toSorted(), (rel) => fs.readFileString(join(folder, rel)).pipe(Effect.map((text) => ({ file: join(folder, rel), text, ...(frameworks.length > 1 && { framework }) }))));
            }),
        )).flat();
        yield* decodeBdnFullJson(reports, { ecosystem, suiteName, includeJob: profile === 'simd', expectedConfiguration: configuration }).pipe(Effect.flatMap(gate.check));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
