import { dirname, join, posix } from 'node:path';
import { env, execPath, platform } from 'node:process';
import { ReadOnlyConformanceTree } from '@nx/conformance';
import { resolveRule } from '@nx/conformance/resolve-rule';
import { conformanceRulesRunner } from '@nx/conformance/rules-runner';
import type { NxJsonConfiguration, ProjectGraph } from '@nx/devkit';
import { readFileMapCache } from '@nx/devkit/internal';
import { Hyperfine } from '@rasm/benchmark/hyperfine';
import type { Suite } from '@rasm/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { run } from '@rasm/process/child/run';
import { Invalidation } from '@rasm/testing/nx/invalidation';
import { Array, Effect, FileSystem, Formatter, Function, Match, Number, Option, Order, Predicate, Record, Schema, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { hashFile } from 'nx/src/native';
import { RemoteCacheProxy } from '#/remote-cache';
import { NxSession } from '#/session';

// --- [TYPES] ---------------------------------------------------------------------------

type Context = Parameters<typeof NxSession.open>[1] & {
    readonly paired: boolean;
    readonly nxJson: NxJsonConfiguration;
    readonly loadGraph: Effect.Effect<{ readonly graph: ProjectGraph; readonly probes: ReturnType<typeof Invalidation.select> }, NxError>;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const SHOW = ['show', 'projects', '--json'];
const TARGETS = '--targets=build,check,test';
const CACHED = /instead of running the command for (?<count>\d+) out of \k<count> tasks/u;
const EDIT_SCRIPT = 'fs.writeFileSync(process.argv[1], `${fs.readFileSync(process.argv[2], "utf8")}\n${process.argv[3].replace("{nonce}", `${Date.now()}-${process.pid}`)}\n`)';
const RM_SCRIPT = 'fs.rmSync(process.argv[1], { recursive: true, force: true })';
const REMOTE_RTT_MS = 40;
const HK_METRICS = ['time_wall_clock', 'time_cpu', 'memory_peak_resident', 'instructions'];
const BATCHED = {
    '@rasm/nx-typescript:check': { target: 'check', limit: 20 },
    '@rasm/nx-rust:cargo': { target: 'check', limit: 20 },
    '@rasm/nx-dotnet:build': { target: 'build', limit: 20 },
    '@rasm/nx-vitest:test': { target: 'test', limit: 12 },
} as const;
const EDIT_PROBES = [
    { ext: 'md', ecosystem: undefined, comment: '<!-- bench-edit:{nonce} -->' },
    { ext: 'ts', ecosystem: 'typescript', comment: '// bench-edit:{nonce}' },
    { ext: 'rs', ecosystem: 'rust', comment: '// bench-edit:{nonce}' },
    { ext: 'swift', ecosystem: 'swift', comment: '// bench-edit:{nonce}' },
    { ext: 'py', ecosystem: 'python', comment: '# bench-edit:{nonce}' },
] as const;
const HK_LANES = [
    { lane: 'lint', flags: ['-p', 'ci', '-p', 'lint'], patterns: ['tests/benchmarks/typescript/nx/package.json', 'tests/benchmarks/typescript/nx/tsconfig.json', 'libs/typescript/developer/benchmark/package.json'], limit: 3 },
    { lane: 'typescript', flags: ['-S', 'oxfmt', '-S', 'oxlint'], patterns: ['libs/typescript/developer/benchmark/errors.ts', 'libs/typescript/developer/benchmark/sample.ts'], limit: 2 },
    { lane: 'rust', flags: ['-p', 'ci', '-p', 'rust'], patterns: ['libs/rust/**/*.rs'], limit: 2 },
    { lane: 'python', flags: ['-p', 'ci', '-p', 'python'], patterns: ['libs/python/**/*.py'], limit: 2 },
    ...(platform === 'darwin' ? [{ lane: 'swift', flags: ['-p', 'ci', '-p', 'swift'], patterns: ['libs/swift/**/*.swift'], limit: 2 }] : []),
] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Projects = Schema.NonEmptyString.pipe(Schema.Array, Schema.fromJsonString);
const Platforms = Schema.Array(Schema.String);
const Plan = Schema.fromJsonString(Schema.Struct({ tasks: Schema.Struct({ tasks: Schema.Record(Schema.String, Schema.Struct({ target: Schema.Struct({ project: Schema.String }) })) }) }));
const FileMap = Schema.fromJsonString(Schema.Struct({ fileMap: Schema.Struct({ projectFileMap: Schema.Record(Schema.String, Schema.Array(Schema.Struct({ file: Schema.NonEmptyString, hash: Schema.NonEmptyString }))) }) }));
const HkRun = Schema.fromJsonString(
    Schema.Struct({
        status: Schema.Literals(['passed', 'failed']),
        duration_ms: Schema.Finite,
        steps: Schema.Array(
            Schema.Struct({
                name: Schema.NonEmptyString,
                status: Schema.String,
                duration_ms: Schema.Finite,
                diagnostics: Schema.Array(Schema.Unknown),
            }),
        ),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const verifyProjects =
    (expected: ReadonlySet<string>) =>
    ({ benchmark, output }: { readonly benchmark: { readonly name: string }; readonly output: string }) =>
        Schema.decodeEffect(Projects)(output).pipe(
            Effect.map((projects) => new Set(projects).symmetricDifference(expected)),
            Effect.filterOrFail(
                ({ size }) => size === 0,
                (differing) => NxError.of({ _tag: 'Mismatch', field: 'project list', expected: `${expected.size} projects`, actual: `differs in ${[...differing].join(', ')}` }, benchmark.name),
            ),
        );

const verifyFileHash = (fs: FileSystem.FileSystem, dataDirectory: string, clone: string, project: string, file: string, name: string) =>
    fs.readFileString(join(dataDirectory, 'file-map.json')).pipe(
        Effect.flatMap(Schema.decodeEffect(FileMap)),
        Effect.map(({ fileMap }) => Array.findFirst(fileMap.projectFileMap[project] ?? [], (entry) => entry.file === file)),
        Effect.filterOrFail(
            (entry) => Option.exists(entry, ({ hash }) => hash === hashFile(join(clone, file))),
            (entry) => NxError.of({ _tag: 'Mismatch', field: `file map hash of ${file}`, expected: hashFile(join(clone, file)) ?? 'native file hash', actual: Option.match(entry, { onNone: () => 'absent', onSome: Struct.get('hash') }) }, name),
        ),
    );

const verifySingleDaemon = <A>(daemon: 'true' | 'false', states: readonly { readonly server: Option.Option<number>; readonly benchmark: A }[], name: string) => {
    const servers = Array.dedupe(states.map(({ server }) => Option.getOrNull(server)));
    return servers.length === 1 && (servers[0] === null) === (daemon === 'false') ? Effect.succeed(states.map(Struct.get('benchmark'))) : Effect.fail(NxError.of({ _tag: 'Mismatch', field: 'daemon process', expected: daemon === 'true' ? 'one daemon serving every run' : 'no daemon', actual: servers.join(', ') }, name));
};

const firstCacheableTarget = (graph: ProjectGraph, project: string, subject: string) =>
    Array.findFirst(Record.toEntries(graph.nodes[project]?.data.targets ?? {}).toSorted(Order.mapInput(Order.String, ([key]) => key)), ([key, { cache, executor }]) => cache === true && executor !== 'nx:noop' && /^(?:check|build)(?:--|$)/u.test(key)).pipe(
        Effect.fromOption(() => NxError.of({ _tag: 'Missing', expected: `cacheable build or check of ${project}` }, subject)),
    );

const seedSyntheticWorkspace = Effect.fnUntraced(function* (workspace: string, count: number) {
    const fs = yield* FileSystem.FileSystem;
    const root = yield* fs.makeTempDirectoryScoped({ prefix: `nx-bench-scale-${count}-` });
    const tier1 = Number.clamp(Math.floor(Math.sqrt(count)), { minimum: 1, maximum: 10 });
    const names = Array.makeBy(count, (index) => `pkg-${String(index).padStart(4, '0')}`);
    yield* fs.writeFileString(join(root, 'package.json'), Formatter.formatJson({ name: 'scale-bench', private: true, workspaces: ['libs/*'] }, { space: 2 }));
    yield* fs.writeFileString(join(root, 'nx.json'), Formatter.formatJson({ neverConnectToCloud: true, useDaemonProcess: false, analytics: false, namedInputs: { default: ['{projectRoot}/**/*', '!{projectRoot}/**/*.md'], production: ['default'] } }, { space: 2 }));
    yield* fs.writeFileString(join(root, 'tsconfig.base.json'), Formatter.formatJson({ compilerOptions: { target: 'esnext', module: 'esnext', moduleResolution: 'bundler', paths: Record.fromIterableWith(names, (name) => [`@scale/${name}`, [`libs/${name}/lib.ts`]]) } }, { space: 2 }));
    yield* fs.symlink(join(workspace, 'node_modules'), join(root, 'node_modules'));
    yield* Effect.forEach(
        names,
        Effect.fnUntraced(function* (name, index) {
            const dir = join(root, 'libs', name);
            const upstream = Match.value(index).pipe(
                Match.when(0, () => undefined),
                Match.when(
                    (i) => i <= tier1,
                    () => names[0],
                ),
                Match.orElse((i) => names[1 + ((i - tier1 - 1) % tier1)]),
            );
            yield* fs.makeDirectory(dir, { recursive: true });
            yield* fs.writeFileString(join(dir, 'package.json'), Formatter.formatJson({ name: `@scale/${name}`, private: true, type: 'module', ...(upstream !== undefined && { dependencies: { [`@scale/${upstream}`]: 'workspace:*' } }) }, { space: 2 }));
            yield* fs.writeFileString(
                join(dir, 'project.json'),
                Formatter.formatJson(
                    {
                        name,
                        projectType: 'library',
                        sourceRoot: `libs/${name}`,
                        targets: {
                            build: { executor: 'nx:noop', cache: true, dependsOn: ['^build'], inputs: ['production', '^production'] },
                            check: { executor: 'nx:noop', cache: true, dependsOn: ['^build'], inputs: ['default', '^production'] },
                        },
                    },
                    { space: 2 },
                ),
            );
            yield* fs.writeFileString(join(dir, 'lib.ts'), upstream === undefined ? `export const value = ${index};\n` : `import { value as parent } from '@scale/${upstream}';\nexport const value = parent + ${index};\n`);
        }),
        { concurrency: 32, discard: true },
    );
    return { root, names };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const suites = {
    graph: Effect.fnUntraced(function* (context: Context) {
        const fs = yield* FileSystem.FileSystem;
        const { graph, probes } = yield* context.loadGraph;
        const expected = new Set(Record.keys(graph.nodes));
        const tsLeaf = yield* Array.findFirst(probes, (probe) => Predicate.isTagged(probe, 'LeafSource') && probe.ecosystem === 'typescript').pipe(Effect.fromOption);
        const listed = verifyProjects(expected);
        const baseStates = yield* Effect.forEach(
            ['false', 'true'] as const,
            Effect.fnUntraced(function* (daemon) {
                const session = yield* NxSession.open(daemon, context);
                const name = daemon === 'true' ? 'graph:daemon' : 'graph:in-process';
                yield* session.run(SHOW);
                const states = yield* Effect.all([
                    session.measure({ args: SHOW, runs: 5, ...(daemon === 'true' ? { name: `${name}:start`, prepare: session.stopDaemon } : { name: `${name}:cold`, variables: { NX_CACHE_PROJECT_GRAPH: 'false' } }) }).pipe(Effect.tap(listed)),
                    session.measure({ name: `${name}:warm`, args: SHOW }).pipe(Effect.tap(listed)),
                    session.measure({ name: `${name}:plan`, args: ['run-many', TARGETS, '--graph=stdout'], runs: 5 }).pipe(
                        Effect.tap(({ benchmark, output }) =>
                            Schema.decodeEffect(Plan)(output).pipe(
                                Effect.filterOrFail(
                                    ({ tasks }) => Record.some(tasks.tasks, ({ target }) => target.project === tsLeaf.project),
                                    ({ tasks }) => NxError.of({ _tag: 'Mismatch', field: 'planned tasks', expected: `tasks of ${tsLeaf.project}`, actual: `${Record.size(tasks.tasks)} tasks without them` }, benchmark.name),
                                ),
                            ),
                        ),
                    ),
                ]);
                return yield* verifySingleDaemon(daemon, states, name);
            }, Effect.scoped),
        ).pipe(Effect.map(Array.flatten));
        const clone = yield* NxSession.clone(context.workspace, { initGit: false });
        const backupDir = yield* fs.makeTempDirectoryScoped({ prefix: 'nx-bench-originals-' });
        const resolvedEditProbes = EDIT_PROBES.flatMap(({ ext, ecosystem, comment }) =>
            Option.toArray(
                (ecosystem === undefined ? Array.findFirst(probes, (probe) => Predicate.isTagged(probe, 'Readme')) : Array.findFirst(probes, (probe) => Predicate.isTagged(probe, 'LeafSource') && probe.ecosystem === ecosystem)).pipe(Option.map((probe) => ({ ext, comment, file: probe.file, project: probe.project }))),
            ),
        );
        const editedBenchmarks = yield* Effect.gen(function* () {
            const session = yield* NxSession.open('false', { ...context, workspace: clone });
            yield* session.run(SHOW);
            return yield* Effect.forEach(
                resolvedEditProbes,
                Effect.fnUntraced(function* ({ ext, comment, file, project }) {
                    const target = join(clone, file);
                    const snapshot = join(backupDir, `${ext}-${posix.basename(file)}`);
                    const original = yield* fs.readFileString(target);
                    yield* fs.writeFileString(snapshot, original);
                    const name = `graph:edited:${ext}`;
                    const measured = yield* session.measure({ name, args: SHOW, runs: 5, prepare: [execPath, '--eval', EDIT_SCRIPT, target, snapshot, comment] }).pipe(
                        Effect.tap(listed),
                        Effect.tap(() => verifyFileHash(fs, session.dataDirectory, clone, project, file, name)),
                    );
                    const plan = yield* session.run(['affected', TARGETS, `--files=${file}`, '--graph=stdout']).pipe(Effect.flatMap(({ stdout }) => Schema.decodeEffect(Plan)(stdout)));
                    const taskCount = Record.size(plan.tasks.tasks);
                    yield* Match.value({ md: ext === 'md', zero: taskCount === 0, matched: Record.some(plan.tasks.tasks, ({ target: taskTarget }) => taskTarget.project === project) }).pipe(
                        Match.when({ md: true, zero: true }, () => Effect.void),
                        Match.when({ md: true }, () => Effect.fail(NxError.of({ _tag: 'Mismatch', field: 'markdown affected tasks', expected: '0 tasks', actual: `${taskCount} tasks (${Record.keys(plan.tasks.tasks).slice(0, 5).join(', ')})` }, name))),
                        Match.when({ matched: true }, () => Effect.void),
                        Match.orElse(() => Effect.fail(NxError.of({ _tag: 'Mismatch', field: 'edited affected tasks', expected: `tasks of ${project}`, actual: `${taskCount} tasks without them` }, name))),
                    );
                    yield* fs.writeFileString(target, original);
                    return {
                        ...measured.benchmark,
                        metrics: {
                            ...measured.benchmark.metrics,
                            ...(ext === 'md' ? { unintended_tasks: { samples: [taskCount] as const, unit: 'count', sampling: 'exact' as const, budget: 'zero-tolerance' as const } } : { affected_tasks: { samples: [taskCount] as const, unit: 'count', sampling: 'exact' as const, budget: 'ceiling' as const } }),
                        },
                    };
                }),
            );
        }).pipe(Effect.scoped);
        const daemonEdited = yield* Effect.gen(function* () {
            const session = yield* NxSession.open('true', { ...context, workspace: clone });
            const target = join(clone, tsLeaf.file);
            const snapshot = join(backupDir, 'daemon-ts-edit');
            const original = yield* fs.readFileString(target);
            yield* fs.writeFileString(snapshot, original);
            yield* session.run(SHOW);
            const state = yield* session.measure({ name: 'graph:daemon:edited:ts', args: SHOW, runs: 5, prepare: [execPath, '--eval', EDIT_SCRIPT, target, snapshot, '// bench-edit:{nonce}'] }).pipe(
                Effect.tap(listed),
                Effect.tap(() => verifyFileHash(fs, session.dataDirectory, clone, tsLeaf.project, tsLeaf.file, 'graph:daemon:edited:ts')),
            );
            yield* fs.writeFileString(target, original);
            return yield* verifySingleDaemon('true', [state], 'graph:daemon:edited');
        }).pipe(Effect.scoped);
        return [...baseStates, ...editedBenchmarks, ...daemonEdited];
    }, Effect.scoped),

    affected: Effect.fnUntraced(function* (context: Context) {
        const fs = yield* FileSystem.FileSystem;
        const { probes } = yield* context.loadGraph;
        const tsLeaf = yield* Array.findFirst(probes, (probe) => Predicate.isTagged(probe, 'LeafSource') && probe.ecosystem === 'typescript').pipe(Effect.fromOption);
        const readme = yield* Array.findFirst(probes, (probe) => Predicate.isTagged(probe, 'Readme')).pipe(Effect.fromOption);
        const clone = yield* NxSession.clone(context.workspace, { initGit: true });
        const target = join(clone, tsLeaf.file);
        yield* fs.writeFileString(target, `${yield* fs.readFileString(target)}\n// bench-affected-probe\n`);
        const containsLeaf = ({ benchmark, output }: { readonly benchmark: { readonly name: string }; readonly output: string }) =>
            Schema.decodeEffect(Projects)(output).pipe(
                Effect.filterOrFail(
                    (projects) => projects.includes(tsLeaf.project),
                    (projects) => NxError.of({ _tag: 'Mismatch', field: 'affected projects', expected: `includes ${tsLeaf.project}`, actual: projects.join(', ') }, benchmark.name),
                ),
            );
        const inProcess = yield* Effect.gen(function* () {
            const session = yield* NxSession.open('false', { ...context, workspace: clone });
            yield* session.run(SHOW);
            const cold = yield* session.measure({ name: 'affected:cold', args: ['show', 'projects', '--affected', '--base=HEAD', '--json'], runs: 5, variables: { NX_CACHE_PROJECT_GRAPH: 'false' } }).pipe(Effect.tap(containsLeaf));
            const warm = yield* session.measure({ name: 'affected:warm', args: ['show', 'projects', '--affected', '--base=HEAD', '--json'], runs: 10 }).pipe(Effect.tap(containsLeaf));
            const mdPlan = yield* session.run(['affected', TARGETS, `--files=${readme.file}`, '--graph=stdout']).pipe(Effect.flatMap(({ stdout }) => Schema.decodeEffect(Plan)(stdout)));
            const mdCount = Record.size(mdPlan.tasks.tasks);
            yield* mdCount === 0 ? Effect.void : Effect.fail(NxError.of({ _tag: 'Mismatch', field: 'markdown affected tasks', expected: '0 tasks', actual: `${mdCount} tasks` }, 'affected:files:md'));
            const md = yield* session.measure({ name: 'affected:files:md', args: ['show', 'projects', '--affected', `--files=${readme.file}`, '--json'], runs: 5 });
            return [cold.benchmark, warm.benchmark, { ...md.benchmark, metrics: { ...md.benchmark.metrics, unintended_tasks: { samples: [mdCount] as const, unit: 'count', sampling: 'exact' as const, budget: 'zero-tolerance' as const } } }];
        }).pipe(Effect.scoped);
        const daemon = yield* Effect.gen(function* () {
            const session = yield* NxSession.open('true', { ...context, workspace: clone });
            yield* session.run(SHOW);
            const warm = yield* session.measure({ name: 'affected:daemon:warm', args: ['show', 'projects', '--affected', '--base=HEAD', '--json'], runs: 10 }).pipe(Effect.tap(containsLeaf));
            return yield* verifySingleDaemon('true', [warm], 'affected:daemon');
        }).pipe(Effect.scoped);
        return [...inProcess, ...daemon];
    }, Effect.scoped),

    sync: Effect.fnUntraced(function* (context: Context) {
        const session = yield* NxSession.open('false', context);
        yield* session.run(SHOW);
        const cold = yield* session.measure({ name: 'sync:cold', args: ['sync:check'], runs: 3, variables: { NX_CACHE_PROJECT_GRAPH: 'false' } });
        const warm = yield* session.measure({ name: 'sync:warm', args: ['sync:check'], runs: 5 });
        return [cold.benchmark, warm.benchmark].map((entry) => ({
            ...entry,
            metrics: { ...entry.metrics, out_of_sync: { samples: [0] as const, unit: 'count', sampling: 'exact' as const, budget: 'zero-tolerance' as const } },
        }));
    }, Effect.scoped),

    conformance: Effect.fnUntraced(function* (context: Context) {
        const { graph } = yield* context.loadGraph;
        const session = yield* NxSession.open('false', context);
        const args = ['conformance:check'];
        yield* session.run(args);
        const { benchmark } = yield* session.measure({ name: 'conformance:check', args, runs: 5 });
        const tree = new ReadOnlyConformanceTree(context.workspace, false);
        const fileMapCache = yield* Effect.fromNullishOr(readFileMapCache()).pipe(Effect.mapError(() => NxError.of({ _tag: 'Missing', expected: 'cached project file map' }, context.workspace)));
        const rules = yield* Effect.forEach(context.nxJson.conformance?.rules ?? [], (entry) =>
            Effect.tryPromise({ try: () => resolveRule(entry), catch: NxError.from({ _tag: 'Refused', detail: 'conformance rule did not load' }, entry.rule) }).pipe(
                Effect.flatMap(({ error, data }) => (data === null ? Effect.fail(NxError.from({ _tag: 'Refused', detail: 'conformance rule did not resolve' }, entry.rule)(error)) : Effect.succeed(data))),
            ),
        );
        return [
            benchmark,
            ...(yield* Effect.forEach(
                rules,
                Effect.fnUntraced(function* (rule) {
                    const evaluate = Effect.tryPromise({
                        try: () => conformanceRulesRunner({ tree, projectGraph: graph, fileMapCache, loadedRules: [rule], applyFixGenerators: false }),
                        catch: NxError.from({ _tag: 'Refused', detail: 'conformance rule threw' }, rule.ruleModule.name),
                    }).pipe(Effect.flatMap(({ ruleResults: [result] }) => Effect.fromNullishOr(result)));
                    yield* evaluate;
                    const results = yield* Effect.all(Array.makeBy(context.mode === 'smoke' ? 1 : 5, () => evaluate));
                    return {
                        name: `conformance:${rule.ruleModule.name}`,
                        metrics: {
                            wall_ns: { samples: Array.map(results, ({ runnerData }) => runnerData.executionTimeMs * 1e6), unit: 'ns', budget: 'latency' as const },
                            violations: { samples: Array.map(results, ({ details }) => details.violations.length), unit: 'count', budget: 'zero-tolerance' as const },
                        },
                    };
                }),
            )),
        ];
    }, Effect.scoped),

    cache: Effect.fnUntraced(function* (context: Context) {
        const { graph, probes } = yield* context.loadGraph;
        const { results, totalFalseInvalidations, readmeAffectedTasks } = yield* Invalidation.evaluate(graph, context.nxJson, probes);
        const findings = results.flatMap(({ probe, affectedTasks, falseInvalidations }) => [...falseInvalidations.map(({ taskId, reason }) => `${probe.file}: ${taskId}: ${reason}`), ...(!Predicate.isTagged(probe, 'Readme') && affectedTasks === 0 ? [`${probe.file}: no task reads it`] : [])]);
        yield* Array.match(findings, { onEmpty: () => Effect.void, onNonEmpty: (refused) => Effect.fail(NxError.of({ _tag: 'Refused', detail: 'edits invalidate tasks their inputs do not declare', findings: refused }, 'cache:invalidation')) });
        const session = yield* NxSession.open('false', context);
        const hostLeafProbes = probes.filter((probe) => Predicate.isTagged(probe, 'LeafSource')).filter(({ project }) => Option.match(Schema.decodeUnknownOption(Platforms)(graph.nodes[project]?.data.metadata?.['platforms']), { onNone: Function.constTrue, onSome: (platforms) => platforms.includes(platform) }));
        const hits = yield* Effect.forEach(
            hostLeafProbes,
            Effect.fnUntraced(function* ({ project, ecosystem }) {
                const name = `cache:hit:${ecosystem}`;
                const [target] = yield* firstCacheableTarget(graph, project, name);
                const args = ['run', `${project}:${target}`];
                yield* session.run(args);
                const { benchmark, output } = yield* session.measure({ name, args, profileTasks: true });
                return yield* CACHED.test(output) ? Effect.succeed(benchmark) : Effect.fail(NxError.of({ _tag: 'Mismatch', field: 'task outcome', expected: 'every task read from the cache', actual: output }, name));
            }),
        );
        const remote = yield* Effect.gen(function* () {
            const tsLeaf = yield* Array.findFirst(hostLeafProbes, ({ ecosystem }) => ecosystem === 'typescript').pipe(Effect.fromOption);
            const [target] = yield* firstCacheableTarget(graph, tsLeaf.project, 'cache:remote');
            const args = ['run', `${tsLeaf.project}:${target}`];
            const proxy = yield* RemoteCacheProxy.open({ rttMs: REMOTE_RTT_MS });
            const clearLocalCache = [execPath, '--eval', RM_SCRIPT, session.cacheDirectory] as const;
            const store = yield* session.measure({ name: 'cache:remote:store', args, runs: 3, prepare: clearLocalCache, variables: proxy.env, profileTasks: true });
            const afterStore = yield* proxy.stats;
            yield* afterStore.puts > 0 ? Effect.void : Effect.fail(NxError.of({ _tag: 'Mismatch', field: 'remote cache puts', expected: '>= 1 PUT to remote cache proxy', actual: `${afterStore.puts}` }, 'cache:remote:store'));
            const hit = yield* session.measure({ name: 'cache:remote:hit', args, runs: 5, prepare: clearLocalCache, variables: proxy.env, profileTasks: true });
            const afterHit = yield* proxy.stats;
            yield* CACHED.test(hit.output) && afterHit.hits > 0 ? Effect.void : Effect.fail(NxError.of({ _tag: 'Mismatch', field: 'remote cache hit', expected: 'cached task output served by remote proxy', actual: `hits=${afterHit.hits}, output=${hit.output.slice(0, 120)}` }, 'cache:remote:hit'));
            return [
                {
                    ...store.benchmark,
                    metrics: {
                        ...store.benchmark.metrics,
                        remote_puts: { samples: [afterStore.puts] as const, unit: 'count', sampling: 'context' as const, budget: 'ceiling' as const },
                        remote_bytes_stored: { samples: [afterStore.bytesStored] as const, unit: 'bytes', sampling: 'context' as const, budget: 'ceiling' as const },
                    },
                },
                {
                    ...hit.benchmark,
                    metrics: {
                        ...hit.benchmark.metrics,
                        remote_hits: { samples: [afterHit.hits] as const, unit: 'count', sampling: 'context' as const, polarity: 'higher' as const, budget: 'ceiling' as const },
                        remote_bytes_served: { samples: [afterHit.bytesServed] as const, unit: 'bytes', sampling: 'context' as const, budget: 'ceiling' as const },
                    },
                },
            ];
        }).pipe(Effect.scoped);
        return [
            {
                name: 'cache:invalidation',
                metrics: {
                    ...Record.fromIterableWith(results, ({ probe, cacheHitRatePct }) => ['ecosystem' in probe ? `${probe._tag}:${probe.ecosystem}` : probe._tag, { samples: [cacheHitRatePct] as const, unit: '%', sampling: 'exact' as const, polarity: 'higher' as const, budget: 'ceiling' as const }]),
                    false_invalidations: { samples: [totalFalseInvalidations] as const, unit: 'count', sampling: 'exact' as const, budget: 'zero-tolerance' as const },
                    readme_affected_tasks: { samples: [readmeAffectedTasks] as const, unit: 'count', sampling: 'exact' as const, budget: 'zero-tolerance' as const },
                },
            },
            ...hits,
            ...remote,
        ];
    }, Effect.scoped),

    batch: Effect.fnUntraced(function* (context: Context) {
        const { graph } = yield* context.loadGraph;
        const session = yield* NxSession.open('false', context);
        const candidates = Record.toEntries(BATCHED).flatMap(([executor, { target, limit }]) => {
            const projects = Record.values(graph.nodes)
                .filter(({ data }) => data.root !== '.' && data.targets?.[target]?.executor === executor && data.tags?.includes('docker') !== true && data.metadata?.['host'] === undefined)
                .map(Struct.get('name'))
                .toSorted(Order.String)
                .slice(0, context.mode === 'smoke' ? 3 : limit);
            return Array.isReadonlyArrayNonEmpty(projects) ? [{ executor, target, projects }] : [];
        });
        return yield* Effect.forEach(
            candidates,
            Effect.fnUntraced(function* ({ executor, target, projects }) {
                const name = `batch:${executor}`;
                const args = ['run-many', '--batch', `--targets=${target}`, `--projects=${projects.join(',')}`];
                yield* session.run(args);
                const { benchmark, reports } = yield* session.measure({ name, args: [...args, '--skip-nx-cache', '--exclude-task-dependencies'], runs: 5, profileTasks: true });
                const batches = reports.filter(({ role }) => role === 'main').map(({ entries }) => entries.filter((entry) => entry.name === 'TaskOrchestrator-run-batch').length);
                return yield* Array.isReadonlyArrayNonEmpty(batches) && !batches.includes(0)
                    ? Effect.succeed({ ...benchmark, metrics: { ...benchmark.metrics, batches: { samples: batches, unit: 'count', budget: 'ceiling' as const }, projects: { samples: [projects.length] as const, unit: 'count', sampling: 'exact' as const, polarity: 'higher' as const, budget: 'ceiling' as const } } })
                    : Effect.fail(NxError.of({ _tag: 'Missing', expected: `batch of ${projects.length} ${target} tasks` }, name));
            }),
        );
    }, Effect.scoped),

    scale: Effect.fnUntraced(function* (context: Context) {
        const sizes = context.mode === 'smoke' ? ([20, 80] as const) : ([50, 200, 500] as const);
        return yield* Effect.forEach(
            sizes,
            Effect.fnUntraced(function* (count) {
                const { root, names } = yield* seedSyntheticWorkspace(context.workspace, count);
                const expected = new Set(names);
                const session = yield* NxSession.open('false', { ...context, workspace: root });
                const graphResult = yield* session.measure({ name: `scale:graph:${count}`, args: SHOW, runs: 5, variables: { NX_CACHE_PROJECT_GRAPH: 'false' } }).pipe(Effect.tap(verifyProjects(expected)));
                const affectedResult = yield* session.measure({ name: `scale:affected:${count}`, args: ['show', 'projects', '--affected', `--files=libs/${names[0]}/lib.ts`, '--json'], runs: 5 }).pipe(Effect.tap(verifyProjects(expected)));
                const projectCount = { project_count: { samples: [count] as const, unit: 'count', sampling: 'exact' as const, budget: 'ceiling' as const } };
                return [
                    { ...graphResult.benchmark, metrics: { ...graphResult.benchmark.metrics, ...projectCount } },
                    { ...affectedResult.benchmark, metrics: { ...affectedResult.benchmark.metrics, ...projectCount } },
                ];
            }, Effect.scoped),
        ).pipe(Effect.map(Array.flatten));
    }, Effect.scoped),

    hk: Effect.fnUntraced(function* (context: Context) {
        const fs = yield* FileSystem.FileSystem;
        const scratch = yield* fs.makeTempDirectoryScoped({ prefix: 'hk-bench-' });
        const pathEntries = [join(context.workspace, 'node_modules/.bin'), ...Array.fromNullishOr(env['PATH'])].join(':');
        const resolvedLanes = yield* Effect.forEach(
            HK_LANES,
            Effect.fnUntraced(function* ({ lane, flags, patterns, limit }) {
                const files = yield* fs.glob([...patterns], { root: context.workspace }).pipe(Effect.map((matched) => matched.toSorted(Order.String).slice(0, limit)));
                return Array.isReadonlyArrayNonEmpty(files) ? [{ lane, flags, files }] : [];
            }),
        ).pipe(Effect.map(Array.flatten));
        return yield* Effect.forEach(
            resolvedLanes,
            Effect.fnUntraced(function* ({ lane, flags, files }) {
                const cacheDir = join(scratch, lane, 'cache');
                const stateDir = join(scratch, lane, 'state');
                const laneEnv = { ...env, PATH: pathEntries, HK_CACHE_DIR: cacheDir, HK_STATE_DIR: stateDir };
                const hkArgv = ['hk', 'check', '--cd', context.workspace, '--format=json', '--no-progress', ...flags, ...files] as const;
                const clearCache = yield* Effect.fromResult(CommandLine.join([execPath, '--eval', RM_SCRIPT, cacheDir]));
                const command = yield* Effect.fromResult(CommandLine.join(hkArgv));
                const measureHk = Effect.fnUntraced(function* (name: string, { prepare, runs }: { readonly prepare?: string; readonly runs: number }) {
                    const outFile = join(scratch, `${name.replaceAll(/[^\w.-]+/gu, '-')}.json`);
                    const { stdout } = yield* run(
                        ['hyperfine', '--shell=none', '--style=none', `--runs=${context.mode === 'smoke' || context.mode === 'profile' ? 1 : runs}`, `--metrics=${HK_METRICS.join(',')}`, `--output=${outFile}`, '--export-json=-', ...(prepare === undefined ? [] : [`--prepare=${prepare}`]), command],
                        { cwd: context.workspace, env: laneEnv, extendEnv: false },
                    );
                    const processed = yield* Hyperfine.entries(stdout, name);
                    const parsed = yield* fs.readFileString(outFile).pipe(Effect.flatMap(Schema.decodeEffect(HkRun)));
                    const ran = parsed.steps.filter(({ status }) => status !== 'skipped');
                    const diagnosticCount = ran.reduce((sum, { diagnostics }) => sum + diagnostics.length, 0);
                    yield* parsed.status === 'passed' && diagnosticCount === 0 ? Effect.void : Effect.fail(NxError.of({ _tag: 'Mismatch', field: 'hk check status', expected: 'passed with 0 diagnostics', actual: `${parsed.status} (${diagnosticCount} diagnostics)` }, name));
                    const failures = processed.flatMap(({ error }) => Array.fromNullishOr(error));
                    return {
                        name,
                        metrics: {
                            ...Record.fromEntries(processed.flatMap(({ metrics }) => Record.toEntries(metrics))),
                            step_count: { samples: [ran.length] as const, unit: 'count', sampling: 'exact' as const, budget: 'ceiling' as const },
                            diagnostics: { samples: [diagnosticCount] as const, unit: 'count', sampling: 'exact' as const, budget: 'zero-tolerance' as const },
                            ...Record.fromIterableWith(ran, ({ name: step, duration_ms }) => [`step_${step}_ns`, { samples: [duration_ms * 1e6] as const, unit: 'ns', budget: 'latency' as const }]),
                        },
                        ...(failures.length > 0 && { error: failures.join('; ') }),
                    } satisfies (typeof Suite.Encoded)['benchmarks'][number];
                });
                const cold = yield* measureHk(`hk:cold:${lane}`, { prepare: clearCache, runs: 3 });
                yield* fs.makeDirectory(dirname(cacheDir), { recursive: true });
                yield* run(hkArgv, { cwd: context.workspace, env: laneEnv, extendEnv: false });
                const warm = yield* measureHk(`hk:warm:${lane}`, { runs: 5 });
                return [cold, warm];
            }),
        ).pipe(Effect.map(Array.flatten));
    }, Effect.scoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { suites };
