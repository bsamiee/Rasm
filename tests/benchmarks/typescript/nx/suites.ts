import { constants } from 'node:fs';
import { cp } from 'node:fs/promises';
import { delimiter, dirname, join } from 'node:path';
import process, { execPath, platform } from 'node:process';
import { hyperfine } from '@rasm/benchmark/hyperfine';
import type { Suite } from '@rasm/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { runProcess } from '@rasm/process/run';
import { serveRemoteCache } from '@rasm/testing-nx/remote-cache';
import { Array, Effect, FileSystem, Number, Option, Order, Record, Result, Schema, String, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { hashFile } from 'nx/src/native';
import { openNxSession } from '#/open-nx-session';

// --- [VALUES] --------------------------------------------------------------------------

const SHOW = ['show', 'projects', '--json'];
const CACHE_HIT_LINE = /instead of running the command for (?<count>\d+) out of \k<count> tasks/v;
const CLONE_EXCLUDES = ['!**/{.git,.artifacts,.build,.cache,.nx,.venv,.swiftpm,.vscode,node_modules,target,dist,bin,obj}/**'];
const BATCH_EXECUTORS = { '@rasm/nx-typescript:build': { target: 'build', limit: 20 }, '@rasm/nx-rust:cargo': { target: 'check', limit: 20 }, '@rasm/nx-dotnet:build': { target: 'build', limit: 20 }, '@rasm/nx-vitest:test': { target: 'test', limit: 12 } } as const;
const TARGETS = `--targets=${Array.dedupe(Record.values(BATCH_EXECUTORS).map(Struct.get('target')))
    .toSorted(Order.String)
    .join(',')}`;
const SOURCES = { typescript: 'ts', dotnet: 'cs' } as const;
const NON_SOURCE = /(?:^|\/)(?:benches|fixtures|tests)\/|(?:^|\/)(?:(?:bench|case|test|ui)_[^\/]+|Package|build|conftest|setup)\.\w+$|(?:Benchmarks?|Tests?|_test|\.(?:bench|config|fuzz|media|spec|test))\.\w+$/v;
const HK_FILES = [
    { name: 'lint', patterns: ['tests/benchmarks/typescript/nx/package.json', 'tests/benchmarks/typescript/typecheck/package.json', 'libs/typescript/developer/benchmark/package.json'], limit: 3 },
    { name: 'typescript', patterns: ['libs/typescript/developer/benchmark/errors.ts', 'libs/typescript/developer/benchmark/sample.ts'], limit: 2 },
    { name: 'rust', patterns: ['libs/rust/**/*.rs'], limit: 2 },
    { name: 'python', patterns: ['libs/python/**/*.py'], limit: 2 },
    ...(platform === 'darwin' ? [{ name: 'swift', patterns: ['libs/swift/**/*.swift'], limit: 2 }] : []),
] as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Context = Parameters<typeof openNxSession>[0];
type Session = Effect.Success<ReturnType<typeof openNxSession>>;

const Projects = Schema.NonEmptyString.pipe(Schema.Array, Schema.fromJsonString);
const Plan = Schema.fromJsonString(Schema.Struct({ tasks: Schema.Struct({ tasks: Schema.Record(Schema.String, Schema.Struct({ target: Schema.Struct({ project: Schema.String }), outputs: Schema.Array(Schema.String) })) }) }));
const HkRun = Schema.fromJsonString(Schema.Struct({ status: Schema.Literals(['passed', 'failed']), duration_ms: Schema.Finite, steps: Schema.Array(Schema.Struct({ name: Schema.NonEmptyString, status: Schema.String, duration_ms: Schema.Finite, diagnostics: Schema.Array(Schema.Unknown) })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const verifyFileHash = (session: Session, clone: string, project: string, file: string, name: string) =>
    session.files.pipe(
        Effect.map((files) => ({ expected: hashFile(join(clone, file)), actual: Array.findFirst(files[project] ?? [], (entry) => entry.file === file).pipe(Option.map(Struct.get('hash'))) })),
        Effect.filterOrFail(
            ({ expected, actual }) => Option.contains(actual, expected),
            ({ expected, actual }) => NxError.of({ _tag: 'Mismatch', field: `file map hash of ${file}`, expected: expected ?? 'native file hash', actual: Option.getOrElse(actual, () => 'absent') }, name),
        ),
    );

const byName = Order.mapInput(Order.String, ([name]: readonly [string, unknown]) => name);

const findLeaf = ({ nodes, dependencies, files }: Effect.Success<Session['graph']>, ecosystem: keyof typeof SOURCES) => {
    const used = new Set(Record.values(dependencies).flatMap((edges) => edges.map(({ target }) => target)));
    const hosted = Record.toEntries(nodes).filter(([project, { data }]) => data.root !== '.' && !used.has(project) && (data.metadata?.platforms ?? [platform]).includes(platform));
    return Array.findFirst(hosted.toSorted(byName), ([project, { data }]) =>
        Option.all({
            project: Option.some(project),
            file: Array.findFirst((files[project] ?? []).map(Struct.get('file')).toSorted(Order.String), (file) => file.endsWith(`.${SOURCES[ecosystem]}`) && !NON_SOURCE.test(file)),
            target: Array.findFirst(Record.toEntries(data.targets ?? {}).toSorted(byName), ([name, { cache, executor }]) => cache === true && executor !== 'nx:noop' && /^(?:build|check)(?:--|$)/v.test(name)).pipe(Option.map(([name]) => name)),
        }),
    );
};

const requireLeaf = (loaded: Effect.Success<Session['graph']>, subject: string) => Effect.fromOption(findLeaf(loaded, 'typescript'), () => NxError.of({ _tag: 'Missing', expected: 'a TypeScript project no other project depends on, with a cacheable build or check' }, subject));

const cloneWorkspace = Effect.fnUntraced(function* (workspace: string) {
    const fs = yield* FileSystem.FileSystem;
    const destination = yield* Effect.flatMap(fs.makeTempDirectoryScoped({ prefix: 'nx-bench-clone-' }), (folder) => fs.realPath(folder));
    const files = yield* (yield* fs.exists(join(workspace, '.git'))) ? Effect.map(runProcess(['git', 'ls-files', '-z', '--cached', '--others', '--exclude-standard'], { cwd: workspace }), ({ stdout }) => stdout.split('\0').filter(String.isNonEmpty)) : fs.glob(['**/*', ...CLONE_EXCLUDES], { root: workspace });
    const clonedPaths = new Set(files.flatMap((file) => Array.unfold(join(workspace, file), (path) => (path === dirname(workspace) ? Option.none() : Option.some([path, dirname(path)] as const)))));
    yield* Effect.tryPromise({ try: () => cp(workspace, destination, { recursive: true, verbatimSymlinks: true, mode: constants.COPYFILE_FICLONE, filter: (source) => clonedPaths.has(source) }), catch: NxError.from({ _tag: 'Unavailable' }, workspace) });
    yield* Effect.forEach(['.venv', 'infra/sdks'], (folder) => Effect.when(fs.symlink(join(workspace, folder), join(destination, folder)), fs.exists(join(workspace, folder))), { discard: true });
    yield* runProcess(['pnpm', 'install', '--offline', '--frozen-lockfile'], { cwd: destination });
    yield* Effect.forEach(
        [
            ['init', '-q'],
            ['add', '-A'],
            ['commit', '-qm', 'base'],
        ],
        (args) => runProcess(['git', '-c', 'core.hooksPath=/dev/null', '-c', 'commit.gpgsign=false', '-c', 'user.name=benchmark', '-c', 'user.email=benchmark@localhost', ...args], { cwd: destination }),
        { discard: true },
    );
    return destination;
});

// --- [BENCHMARKS] ----------------------------------------------------------------------

const suites = {
    graph: Effect.fnUntraced(function* (context: Context) {
        const fs = yield* FileSystem.FileSystem;
        const live = yield* openNxSession(context);
        const loaded = yield* live.graph;
        const expected = new Set(Record.keys(loaded.nodes));
        const leaf = yield* requireLeaf(loaded, 'graph');
        const verifyProjects = ({ benchmark, output }: { readonly benchmark: { readonly name: string }; readonly output: string }) =>
            Schema.decodeEffect(Projects)(output).pipe(
                Effect.map((projects) => new Set(projects).symmetricDifference(expected)),
                Effect.filterOrFail(
                    ({ size }) => size === 0,
                    (differing) => NxError.of({ _tag: 'Mismatch', field: 'project list', expected: `${expected.size} projects`, actual: `differs in ${[...differing].join(', ')}` }, benchmark.name),
                ),
            );
        const cold = yield* live.measure({ name: 'graph:cold', args: SHOW, variables: { NX_CACHE_PROJECT_GRAPH: 'false' } }).pipe(Effect.tap(verifyProjects));
        const warm = yield* live.measure({ name: 'graph:warm', args: SHOW }).pipe(Effect.tap(verifyProjects));
        const plan = yield* live.measure({ name: 'graph:plan', args: ['run-many', TARGETS, '--graph=stdout'] }).pipe(
            Effect.tap(({ benchmark, output }) =>
                Schema.decodeEffect(Plan)(output).pipe(
                    Effect.filterOrFail(
                        ({ tasks }) => Record.some(tasks.tasks, ({ target }) => target.project === leaf.project),
                        ({ tasks }) => NxError.of({ _tag: 'Mismatch', field: 'planned tasks', expected: `tasks of ${leaf.project}`, actual: `${Record.size(tasks.tasks)} tasks without them` }, benchmark.name),
                    ),
                ),
            ),
        );
        const clone = yield* cloneWorkspace(context.workspace);
        const session = yield* openNxSession({ ...context, workspace: clone });
        yield* session.run(SHOW);
        const edited = yield* Effect.forEach(
            Struct.keys(SOURCES).flatMap((ecosystem) => Option.toArray(findLeaf(loaded, ecosystem)).map(({ project, file }) => ({ ext: SOURCES[ecosystem], project, file }))),
            Effect.fnUntraced(function* ({ ext, file, project }) {
                const target = join(clone, file);
                const source = join(context.workspace, file);
                const name = `graph:edited:${ext}`;
                const measured = yield* session.measure({ name, args: SHOW, prepare: [execPath, '--eval', 'fs.writeFileSync(process.argv[1], `${fs.readFileSync(process.argv[2], "utf8")}\n// ${Date.now()}-${process.pid}\n`)', target, source] }).pipe(
                    Effect.tap(verifyProjects),
                    Effect.tap(() => verifyFileHash(session, clone, project, file, name)),
                );
                yield* fs.copyFile(source, target);
                return measured.benchmark;
            }),
        );
        return [cold.benchmark, warm.benchmark, plan.benchmark, ...edited];
    }, Effect.scoped),

    affected: Effect.fnUntraced(function* (context: Context) {
        const fs = yield* FileSystem.FileSystem;
        const clone = yield* cloneWorkspace(context.workspace);
        const session = yield* openNxSession({ ...context, workspace: clone });
        const tsLeaf = yield* requireLeaf(yield* session.graph, 'affected');
        const target = join(clone, tsLeaf.file);
        yield* fs.writeFileString(target, `${yield* fs.readFileString(target)}\n// bench-affected-probe\n`);
        const containsLeaf = ({ benchmark, output }: { readonly benchmark: { readonly name: string }; readonly output: string }) =>
            Schema.decodeEffect(Projects)(output).pipe(
                Effect.filterOrFail(
                    (projects) => projects.includes(tsLeaf.project),
                    (projects) => NxError.of({ _tag: 'Mismatch', field: 'affected projects', expected: `includes ${tsLeaf.project}`, actual: projects.join(', ') }, benchmark.name),
                ),
            );
        const args = ['show', 'projects', '--affected', '--base=HEAD', '--json'];
        yield* session.run(SHOW);
        const cold = yield* session.measure({ name: 'affected:cold', args, variables: { NX_CACHE_PROJECT_GRAPH: 'false' } }).pipe(Effect.tap(containsLeaf));
        const warm = yield* session.measure({ name: 'affected:warm', args }).pipe(Effect.tap(containsLeaf));
        return [cold.benchmark, warm.benchmark];
    }, Effect.scoped),

    sync: Effect.fnUntraced(function* (context: Context) {
        const session = yield* openNxSession(context);
        yield* session.run(SHOW);
        const cold = yield* session.measure({ name: 'sync:cold', args: ['sync:check'], variables: { NX_CACHE_PROJECT_GRAPH: 'false' } });
        const warm = yield* session.measure({ name: 'sync:warm', args: ['sync:check'] });
        return [cold.benchmark, warm.benchmark];
    }, Effect.scoped),

    conformance: Effect.fnUntraced(function* (context: Context) {
        const session = yield* openNxSession(context);
        const args = ['conformance:check'];
        yield* session.run(args);
        const { benchmark } = yield* session.measure({ name: 'conformance:check', args });
        return [benchmark];
    }, Effect.scoped),

    cache: Effect.fnUntraced(function* (context: Context) {
        const fs = yield* FileSystem.FileSystem;
        const session = yield* openNxSession(context);
        const { nodes, files } = yield* session.graph;
        const bundled = Record.values(nodes).filter(({ data }) => data.metadata?.technologies?.includes('vite') === true && data.targets?.['build']?.cache === true);
        const { name: project } = yield* Array.match(bundled, {
            onEmpty: () => Effect.fail(NxError.of({ _tag: 'Missing', expected: 'a project Vite builds into the cache' }, 'cache')),
            onNonEmpty: (built) =>
                Effect.succeed(
                    Array.max(
                        built,
                        Order.mapInput(Order.Number, ({ name }) => files[name]?.length ?? 0),
                    ),
                ),
        });
        const args = ['run', `${project}:build`];
        const { tasks } = (yield* Effect.flatMap(session.run([...args, '--graph=stdout']), ({ stdout }) => Schema.decodeEffect(Plan)(stdout))).tasks;
        const outputs = (tasks[`${project}:build`]?.outputs ?? []).map((output) => join(context.workspace, output));
        yield* session.run(args);
        const restored = ({ output }: { readonly output: string }) =>
            Effect.forEach(outputs, (path) => fs.exists(path)).pipe(
                Effect.filterOrFail(
                    (exist) => CACHE_HIT_LINE.test(output) && Array.isReadonlyArrayNonEmpty(exist) && exist.every(Boolean),
                    () => NxError.of({ _tag: 'Mismatch', field: 'task outcome', expected: `every task read from the cache and ${outputs.join(', ')} in place`, actual: output.slice(-400) }, project),
                ),
            );
        const local = yield* session.measure({ name: 'cache:hit', args, prepare: ['rm', '-rf', ...outputs] }).pipe(Effect.tap(restored));
        const remote = yield* Effect.gen(function* () {
            const server = yield* serveRemoteCache(Effect.delay('40 millis'));
            const clearLocalCache = ['rm', '-rf', session.cacheDirectory, ...outputs] as const;
            const clearBoth = [execPath, '--input-type=module', '--eval', `import fs from 'node:fs'; fs.rmSync(process.argv[1], { recursive: true, force: true }); await fetch(process.argv[2], { method: 'DELETE' })`, session.cacheDirectory, server.reset] as const;
            const store = yield* session.measure({ name: 'cache:remote:store', args, prepare: clearBoth, variables: { ...server.variables, CI: 'true' } });
            const afterStore = yield* server.transfers;
            yield* afterStore.stored.length > 0 && afterStore.served.length === 0 ? Effect.void : Effect.fail(NxError.of({ _tag: 'Mismatch', field: 'remote cache store', expected: 'writes and zero hits', actual: `${afterStore.stored.length} writes, ${afterStore.served.length} hits` }, store.benchmark.name));
            const hit = yield* session.measure({ name: 'cache:remote:hit', args, prepare: clearLocalCache, variables: server.variables }).pipe(Effect.tap(restored));
            const afterHit = yield* server.transfers;
            yield* afterHit.served.length > 0 ? Effect.void : Effect.fail(NxError.of({ _tag: 'Mismatch', field: 'remote cache hit', expected: 'entries served by the remote cache', actual: '0' }, 'cache:remote:hit'));
            return [
                {
                    ...store.benchmark,
                    metrics: {
                        ...store.benchmark.metrics,
                        remote_puts: { samples: [afterStore.stored.length] as const, unit: 'count', sampling: 'context' as const, budget: 'ceiling' as const },
                        remote_bytes_stored: { samples: [Number.sumAll(afterStore.stored)] as const, unit: 'bytes', sampling: 'context' as const, budget: 'ceiling' as const },
                    },
                },
                {
                    ...hit.benchmark,
                    metrics: {
                        ...hit.benchmark.metrics,
                        remote_hits: { samples: [afterHit.served.length] as const, unit: 'count', sampling: 'context' as const, polarity: 'higher' as const, budget: 'ceiling' as const },
                        remote_bytes_served: { samples: [Number.sumAll(afterHit.served)] as const, unit: 'bytes', sampling: 'context' as const, budget: 'ceiling' as const },
                    },
                },
            ];
        }).pipe(Effect.scoped);
        return [local.benchmark, ...remote];
    }, Effect.scoped),

    batch: Effect.fnUntraced(function* (context: Context) {
        const session = yield* openNxSession(context);
        const { nodes } = yield* session.graph;
        const candidates = Record.toEntries(BATCH_EXECUTORS).flatMap(([executor, { target, limit }]) => {
            const projects = Record.values(nodes)
                .filter(({ data }) => data.root !== '.' && data.targets?.[target]?.executor === executor && data.metadata?.host === undefined)
                .map(Struct.get('name'))
                .toSorted(Order.String)
                .slice(0, limit);
            return Array.isReadonlyArrayNonEmpty(projects) ? [{ executor, target, projects }] : [];
        });
        return yield* Effect.forEach(
            candidates,
            Effect.fnUntraced(function* ({ executor, target, projects }) {
                const name = `batch:${executor}`;
                const args = ['run-many', '--batch', `--targets=${target}`, `--projects=${projects.join(',')}`];
                yield* session.run(args);
                const { benchmark, reports } = yield* session.measure({ name, args: [...args, '--skip-nx-cache', '--exclude-task-dependencies'] });
                const batches = reports.map(({ entries }) => entries.filter((entry) => entry.name === 'TaskOrchestrator-run-batch').length);
                return yield* Array.isReadonlyArrayNonEmpty(batches) && !batches.includes(0) ? Effect.succeed(benchmark) : Effect.fail(NxError.of({ _tag: 'Missing', expected: `batch of ${projects.length} ${target} tasks` }, name));
            }),
        );
    }, Effect.scoped),

    hk: Effect.fnUntraced(function* (context: Context) {
        const fs = yield* FileSystem.FileSystem;
        const workspace = yield* cloneWorkspace(context.workspace);
        const scratch = yield* fs.makeTempDirectoryScoped({ prefix: 'hk-bench-' });
        const inherited = { ...process.env, ...context.environment };
        const env = { ...inherited, PATH: [join(workspace, 'node_modules/.bin'), ...Array.fromNullishOr(inherited['PATH'])].join(delimiter) };
        const checked = yield* Effect.forEach(
            HK_FILES,
            Effect.fnUntraced(function* ({ name, patterns, limit }) {
                const files = (yield* fs.glob([...patterns], { root: workspace })).toSorted(Order.String).slice(0, limit);
                return Array.isReadonlyArrayNonEmpty(files) ? [{ name, files }] : [];
            }),
        ).pipe(Effect.map(Array.flatten));
        return yield* Effect.forEach(
            checked,
            Effect.fnUntraced(function* ({ name, files }) {
                const cacheDir = join(scratch, name, 'cache');
                const stateDir = join(scratch, name, 'state');
                const checkEnv = { ...env, HK_CACHE_DIR: cacheDir, HK_STATE_DIR: stateDir };
                const hkArgv = ['hk', 'check', '--format=json', '--no-progress', ...files] as const;
                const restore = ['git', 'restore', '--worktree', '--', ...files] as const;
                const restoreCold = yield* Effect.fromResult(Result.all([CommandLine.join(restore), CommandLine.join(['rm', '-rf', cacheDir])]));
                const measureHk = Effect.fnUntraced(function* (state: 'cold' | 'warm', prepare: readonly [string, ...string[]]) {
                    const series = `hk:${state}:${name}`;
                    const output = join(scratch, `${name}-${state}.json`);
                    const processed = yield* hyperfine(hkArgv, { name: series, runs: 1, output, prepare, cwd: workspace, env: checkEnv });
                    const parsed = yield* fs.readFileString(output).pipe(Effect.flatMap(Schema.decodeEffect(HkRun)));
                    const ran = parsed.steps.filter(({ status }) => status !== 'skipped');
                    const diagnosticCount = Number.sumAll(ran.map(({ diagnostics }) => diagnostics.length));
                    yield* parsed.status === 'passed' && diagnosticCount === 0 ? Effect.void : Effect.fail(NxError.of({ _tag: 'Mismatch', field: 'hk check status', expected: 'passed with 0 diagnostics', actual: `${parsed.status} (${diagnosticCount} diagnostics)` }, name));
                    const failures = processed.flatMap(({ error }) => Array.fromNullishOr(error));
                    return {
                        name: series,
                        metrics: {
                            ...Record.fromEntries(processed.flatMap(({ metrics }) => Record.toEntries(metrics))),
                            ...Record.fromIterableWith(ran, ({ name: step, duration_ms }) => [`step_${step}_ns`, { samples: [duration_ms * 1e6] as const, unit: 'ns', budget: 'latency' as const, sampling: 'context' as const }]),
                        },
                        ...(failures.length > 0 && { error: failures.join('; ') }),
                    } satisfies (typeof Suite.Case)['Encoded'];
                });
                return yield* Effect.all([measureHk('cold', ['sh', '-c', restoreCold.join(' && ')]), measureHk('warm', restore)]);
            }),
        ).pipe(Effect.map(Array.flatten));
    }, Effect.scoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { suites };
