import { dirname, join, resolve } from 'node:path';
import { arch, platform } from 'node:process';
import { detectPackageManager, getPackageManagerCommand, targetToTargetString } from '@nx/devkit';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Order, Record, Schema, Struct } from 'effect';
import { decodeBdnFullJson } from '#/executors/bench/decode';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOSTS = ['dotnet', 'metal', 'rhino'] as const;
const PROFILES = {
    default: HOSTS,
    smoke: HOSTS,
    proxy: HOSTS,
    analysis: ['dotnet', 'metal'],
    simd: ['dotnet'],
    trace: HOSTS,
} as const;
const FULL_REPORT = '-report-full.json';
const SAMPLE_MARKER = '-samples-';
const RUNTIME = ['alloc_bytes', 'alloc_count', 'gc_pause_ns', 'jit_ns', 'jit_methods'];
const REQUIRED = {
    trace: RUNTIME,
    default: [...RUNTIME, 'live_bytes', ...(['linux', 'darwin'].includes(platform) ? ['footprint_bytes', 'footprint_growth_bytes'] : []), ...(platform === 'darwin' && arch === 'arm64' ? ['instructions', 'cycles'] : [])],
};
const STDIO = { stdout: 'inherit', stderr: 'inherit' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const NativePlan = Schema.Struct({ tree: Schema.String, presets: Schema.NonEmptyArray(Schema.Struct({ configure: Schema.NonEmptyString })) });
const hasCpp = Schema.is(Schema.Array(Schema.String));

// --- [OPERATIONS] ----------------------------------------------------------------------

const runnable = (ecosystem = 'dotnet') => ({ ecosystem, profiles: Record.filter(PROFILES, (hosts) => hosts.some((host) => host === ecosystem)) });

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
            benchHost: Schema.optionalKey(Schema.Literals(['metal', 'rhino'])).annotate({ description: 'Optional host runtime declared via MSBuild BenchHost property' }),
            profile: executor.defaulted(Schema.Literals(Struct.keys(PROFILES)), 'default', 'BenchmarkDotNet execution profile'),
            paired: executor.defaulted(Schema.Boolean, false, 'Compares alternating fresh processes from the merge base and current workspace'),
            baseRef: executor.defaulted(Schema.NonEmptyString, 'origin/main', 'Ref whose merge base with HEAD a paired run measures as its base'),
            noBuild: executor.defaulted(Schema.Boolean, false, 'Skips MSBuild before running benchmark projects'),
            ...BenchGate.options({ alpha: 0.05, minDeltaRatio: 0.05, noiseFloorNs: 50, tailRatio: 0.1, allocTolerance: 0.01, allocToleranceBytes: 64 }),
        }).annotate({
            description: 'Runs BenchmarkDotNet with full reports, iteration samples, stored count baselines, and paired timing comparisons',
        }),
        function* ({ project, configuration, frameworks, arguments: stated, suite, outputDir, benchHost, profile, paired, baseRef, noBuild, __unparsed__: words, ...gating }, { root, project: node, projectGraph }) {
            const fs = yield* FileSystem.FileSystem;
            const artifactsDir = resolve(root, outputDir);
            const { ecosystem, profiles } = runnable(benchHost);
            yield* profiles[profile] === undefined ? Effect.fail(NxError.of({ _tag: 'Refused', detail: `${profile} profile runs on ${PROFILES[profile].join(' and ')} benchmarks alone` }, node.name)) : Effect.void;
            yield* paired && (profile !== 'default' || words.length > 0) ? Effect.fail(NxError.of({ _tag: 'Refused', detail: 'Paired timing requires the default profile and complete benchmark coverage' }, node.name)) : Effect.void;
            const suiteName = suite ?? node.name;
            yield* fs.makeDirectory(artifactsDir, { recursive: true });
            const output = yield* fs.makeTempDirectory({ directory: artifactsDir, prefix: 'run-' });
            const gate = yield* BenchGate.open({ root, ecosystem, suite: suiteName, diagnostic: paired || profile !== 'default', words, artifact: join(output, 'suite.json'), ...gating });
            const command = (at: string, framework: string) => {
                const file = resolve(at, project);
                return { argv: [file, '--configuration', configuration, '--framework', framework] as const, cwd: dirname(file) };
            };
            const build = (at: string) =>
                Effect.forEach(
                    noBuild ? [] : frameworks,
                    (framework) => {
                        const { argv, cwd } = command(at, framework);
                        return run(['dotnet', 'build', ...argv], { cwd, ...STDIO });
                    },
                    { discard: true },
                );
            const round = Effect.fnUntraced(function* (at: string, label: string) {
                const reports = yield* Effect.forEach(
                    frameworks,
                    Effect.fnUntraced(function* (framework) {
                        const folder = join(output, label, framework);
                        yield* fs.makeDirectory(folder, { recursive: true });
                        const { argv, cwd } = command(at, framework);
                        const program = ['dotnet', 'run', '--no-build', '--project', ...argv, '--', '--artifacts', folder, '--exporters', 'fulljson', ...stated, ...words] as const;
                        const invocation = platform === 'darwin' && profile !== 'smoke' ? (['caffeinate', '-dims', ...program] as const) : program;
                        yield* run(invocation, { cwd, env: { ARTIFACTS_DIR: folder, BENCH_PROFILE: profile }, ...STDIO });
                        const paths = yield* fs.glob(`**/{*${FULL_REPORT},*${SAMPLE_MARKER}*.json}`, { root: folder });
                        const grouped = Map.groupBy(paths, (path) => path.slice(0, path.endsWith(FULL_REPORT) ? -FULL_REPORT.length : path.lastIndexOf(SAMPLE_MARKER)));
                        yield* grouped.size > 0 ? Effect.void : Effect.fail(NxError.of({ _tag: 'Missing', expected: `${folder}/**/*${FULL_REPORT}` }, node.name));
                        const read = (relative: string) => {
                            const file = join(folder, relative);
                            return Effect.map(fs.readFileString(file), (text) => ({ file, text }));
                        };
                        return yield* Effect.forEach(
                            [...grouped].toSorted(([left], [right]) => Order.String(left, right)),
                            Effect.fnUntraced(function* ([prefix, files]) {
                                const report = `${prefix}${FULL_REPORT}`;
                                yield* files.includes(report) ? Effect.void : Effect.fail(NxError.of({ _tag: 'Refused', detail: 'BenchmarkDotNet iteration files have no matching Full JSON report', findings: [join(folder, report)] }, node.name));
                                const [doc, companions] = yield* Effect.all([
                                    read(report),
                                    Effect.forEach(
                                        files.filter((file) => file !== report),
                                        read,
                                    ),
                                ]);
                                return { ...doc, companions, ...(frameworks.length > 1 && { framework }) };
                            }),
                        );
                    }),
                );
                const required = profile === 'default' || profile === 'trace' ? REQUIRED[profile] : [];
                const measured = yield* decodeBdnFullJson(reports.flat(), { ecosystem, suiteName, includeJob: profile === 'simd', required });
                yield* Effect.forEach(
                    required.length === 0 ? [] : ['nettrace', 'runtime.json'],
                    Effect.fnUntraced(function* (extension) {
                        const directory = join(output, label);
                        const files = yield* fs.glob(`**/*.${extension}`, { root: directory });
                        const populated = yield* Effect.filter(files, (file) => fs.stat(join(directory, file)).pipe(Effect.map(({ size }) => size > 0n)));
                        yield* files.length === measured.benchmarks.length && populated.length === files.length ? Effect.void : Effect.fail(NxError.of({ _tag: 'Refused', detail: `Expected ${measured.benchmarks.length} nonempty *.${extension} files, found ${populated.length} nonempty of ${files.length}` }, directory));
                    }),
                    { discard: true },
                );
                return measured;
            });
            yield* build(root);
            const prepared = yield* paired
                ? Effect.gen(function* () {
                      const linked = Reach(
                          Record.keys(projectGraph.nodes),
                          Record.values(projectGraph.dependencies).flatMap((edges) => edges.map(({ source, target }) => [source, target] as const)),
                      );
                      const builds = linked.reach([node.name]).flatMap((name) => {
                          const data = projectGraph.nodes[name]?.data;
                          const technologies: unknown = data?.metadata?.technologies;
                          const target = data?.targets?.['build'];
                          return hasCpp(technologies) && technologies.includes('cpp') && target !== undefined ? [{ name, target }] : [];
                      });
                      const install = builds.length === 0 ? [] : getPackageManagerCommand(detectPackageManager(root), root).ciInstall.split(' ');
                      const { tree, sha } = yield* BenchGate.base({ root, ref: baseRef, ...(Array.isArrayNonEmpty(install) && { install }) });
                      yield* builds.length > 0 && !noBuild
                          ? Effect.gen(function* () {
                                const config = configuration.toLowerCase();
                                const owners = new Map(Record.values(projectGraph.nodes).flatMap(({ name, data }) => (data.targets?.['configure'] === undefined ? [] : [[data.root, name] as const])));
                                const configures = yield* Effect.forEach(
                                    builds,
                                    Effect.fnUntraced(function* ({ name, target: { configurations, defaultConfiguration, options } }) {
                                        const plan = yield* NxWorkspace.decode<typeof NativePlan, unknown>(NativePlan, name)({ ...options, ...(configurations?.[config] ?? configurations?.[defaultConfiguration ?? '']) });
                                        const owner = yield* Effect.fromNullishOr(owners.get(plan.tree)).pipe(Effect.mapError(() => NxError.of({ _tag: 'Missing', expected: 'Nx configure target for the native dependency tree' }, plan.tree)));
                                        return plan.presets.map(({ configure }) => targetToTargetString({ project: owner, target: 'configure', configuration: configure }));
                                    }),
                                );
                                yield* Effect.forEach(
                                    [...new Set(configures.flat()), targetToTargetString({ project: node.name, target: 'build', configuration: config })],
                                    (target) =>
                                        run(['node', join(tree, 'node_modules', 'nx', 'bin', 'nx.js'), 'run', target, '--outputStyle=static'], {
                                            cwd: tree,
                                            env: { NX_DAEMON: 'false', NX_WORKSPACE_DATA_DIRECTORY: join(tree, '.cache', 'nx', 'workspace-data'), ARTIFACTS_DIR: join(tree, '.artifacts') },
                                            ...STDIO,
                                        }),
                                    { discard: true },
                                );
                            })
                          : build(tree);
                      return { tree, sha };
                  })
                : Effect.undefined;
            const sample = (index: number) => {
                const base = prepared === undefined ? Effect.undefined : round(prepared.tree, `base-${index}`);
                const head = round(root, `head-${index}`);
                return Effect.all(index % 2 === 1 ? { base, head } : { head, base });
            };
            const first = yield* sample(1);
            const count = paired || (profile === 'default' && gating.baselinesDir !== undefined) ? gate.required(first.head, paired ? 'paired' : 'stored') : 1;
            const measured = Array.make(first, ...(yield* Effect.forEach(Array.range(1, count).slice(1), sample)));
            const candidate = yield* Suite.merge(Array.map(measured, Struct.get('head')));
            const baselineRounds = measured.flatMap(({ base }) => Array.fromNullishOr(base));
            yield* prepared === undefined
                ? gate.check(candidate)
                : Array.match(baselineRounds, {
                      onEmpty: () => Effect.fail(NxError.of({ _tag: 'Missing', expected: 'paired baseline measurements' }, suiteName)),
                      onNonEmpty: (rounds) => Suite.merge(rounds).pipe(Effect.flatMap((baseline) => gate.compare(new Suite({ ...baseline, host: { platform, arch, ...baseline.host, commit: prepared.sha } }), candidate))),
                  });
        },
    ),
    { runnable },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
