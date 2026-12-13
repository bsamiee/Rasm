import { join, posix } from 'node:path';
import { execPath, platform } from 'node:process';
import { ReadOnlyConformanceTree } from '@nx/conformance';
import { resolveRule } from '@nx/conformance/resolve-rule';
import { conformanceRulesRunner } from '@nx/conformance/rules-runner';
import type { NxJsonConfiguration, ProjectGraph } from '@nx/devkit';
import { readFileMapCache } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { Invalidation } from '@rasm/testing/nx/invalidation';
import { Array, Effect, FileSystem, Function, Option, Order, Predicate, Record, Schema, Struct } from 'effect';
import { hashFile } from 'nx/src/native';
import { NxSession } from '#/session';

// --- [TYPES] ---------------------------------------------------------------------------

type Context = Parameters<typeof NxSession.open>[1] & { readonly graph: ProjectGraph; readonly nxJson: NxJsonConfiguration; readonly probes: ReturnType<typeof Invalidation.select> };

// --- [CONSTANTS] -----------------------------------------------------------------------

const SHOW = ['show', 'projects', '--json'];
const TARGETS = '--targets=build,check,test';
const CACHED = /instead of running the command for (?<count>\d+) out of \k<count> tasks/u;
const BATCHED = {
    '@rasm/nx-typescript:check': { target: 'check', limit: 20 },
    '@rasm/nx-rust:cargo': { target: 'check', limit: 20 },
    '@rasm/nx-dotnet:build': { target: 'build', limit: 20 },
    '@rasm/nx-vitest:test': { target: 'test', limit: 12 },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Projects = Schema.NonEmptyString.pipe(Schema.Array, Schema.fromJsonString);
const Platforms = Schema.Array(Schema.String);
const Plan = Schema.fromJsonString(Schema.Struct({ tasks: Schema.Struct({ tasks: Schema.Record(Schema.String, Schema.Struct({ target: Schema.Struct({ project: Schema.String }) })) }) }));
const FileMap = Schema.fromJsonString(Schema.Struct({ fileMap: Schema.Struct({ projectFileMap: Schema.Record(Schema.String, Schema.Array(Schema.Struct({ file: Schema.NonEmptyString, hash: Schema.NonEmptyString }))) }) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const suites = {
    graph: Effect.fnUntraced(function* (context: Context) {
        const fs = yield* FileSystem.FileSystem;
        const expected = new Set(Record.keys(context.graph.nodes));
        const { file, project } = yield* Array.findFirst(context.probes, (probe) => Predicate.isTagged(probe, 'LeafSource')).pipe(Effect.fromOption);
        const edited = posix.join(posix.dirname(file), 'nx-bench-edit.ts');
        yield* Effect.addFinalizer(() => Effect.orDie(fs.remove(edited, { force: true })));
        const listed = ({ benchmark, output }: { readonly benchmark: { readonly name: string }; readonly output: string }) =>
            Schema.decodeEffect(Projects)(output).pipe(
                Effect.map((projects) => new Set(projects).symmetricDifference(expected)),
                Effect.filterOrFail(
                    ({ size }) => size === 0,
                    (differing) => NxError.of({ _tag: 'Mismatch', field: 'project list', expected: `${expected.size} projects`, actual: `differs in ${[...differing].join(', ')}` }, benchmark.name),
                ),
            );
        const planned = ({ benchmark, output }: { readonly benchmark: { readonly name: string }; readonly output: string }) =>
            Schema.decodeEffect(Plan)(output).pipe(
                Effect.filterOrFail(
                    ({ tasks }) => Record.some(tasks.tasks, ({ target }) => target.project === project),
                    ({ tasks }) => NxError.of({ _tag: 'Mismatch', field: 'planned tasks', expected: `tasks of ${project}`, actual: `${Record.size(tasks.tasks)} tasks without them` }, benchmark.name),
                ),
            );
        return yield* Effect.forEach(
            ['false', 'true'] as const,
            Effect.fnUntraced(function* (daemon) {
                const session = yield* NxSession.open(daemon, context);
                const name = daemon === 'true' ? 'graph:daemon' : 'graph:in-process';
                yield* session.run(SHOW);
                const states = yield* Effect.all([
                    session.measure({ args: SHOW, runs: 5, ...(daemon === 'true' ? { name: `${name}:start`, prepare: NxSession.stopDaemon } : { name: `${name}:cold`, variables: { NX_CACHE_PROJECT_GRAPH: 'false' } }) }).pipe(Effect.tap(listed)),
                    session.measure({ name: `${name}:warm`, args: SHOW }).pipe(Effect.tap(listed)),
                    session.measure({ name: `${name}:edited`, args: SHOW, prepare: [execPath, '--eval', "fs.writeFileSync(process.argv[1], `export const edited = '${crypto.randomUUID()}';`)", edited] }).pipe(
                        Effect.tap(listed),
                        Effect.tap(({ benchmark }) =>
                            fs.readFileString(join(session.dataDirectory, 'file-map.json')).pipe(
                                Effect.flatMap(Schema.decodeEffect(FileMap)),
                                Effect.map(({ fileMap }) => Array.findFirst(fileMap.projectFileMap[project] ?? [], (entry) => entry.file === edited)),
                                Effect.filterOrFail(
                                    (entry) => Option.exists(entry, ({ hash }) => hash === hashFile(edited)),
                                    (entry) => NxError.of({ _tag: 'Mismatch', field: `file map hash of ${edited}`, expected: hashFile(edited) ?? 'native file hash', actual: Option.match(entry, { onNone: () => 'absent', onSome: Struct.get('hash') }) }, benchmark.name),
                                ),
                            ),
                        ),
                    ),
                    session.measure({ name: `${name}:affected`, args: ['affected', TARGETS, `--files=${file}`, '--graph=stdout'] }).pipe(Effect.tap(planned)),
                    session.measure({ name: `${name}:plan`, args: ['run-many', TARGETS, '--graph=stdout'], runs: 5 }).pipe(Effect.tap(planned)),
                ]);
                const servers = Array.dedupe(states.map(({ server }) => Option.getOrNull(server)));
                return yield* servers.length === 1 && (servers[0] === null) === (daemon === 'false')
                    ? Effect.succeed(states.map(Struct.get('benchmark')))
                    : Effect.fail(NxError.of({ _tag: 'Mismatch', field: 'daemon process', expected: daemon === 'true' ? 'one daemon serving every run' : 'no daemon', actual: servers.join(', ') }, name));
            }, Effect.scoped),
        ).pipe(Effect.map(Array.flatten));
    }, Effect.scoped),
    cache: Effect.fnUntraced(function* (context: Context) {
        const { graph, nxJson, probes } = context;
        const { results } = yield* Invalidation.evaluate(graph, nxJson, probes);
        const findings = results.flatMap(({ probe, affectedTasks, falseInvalidations }) => [...falseInvalidations.map(({ taskId, reason }) => `${probe.file}: ${taskId}: ${reason}`), ...(!Predicate.isTagged(probe, 'Readme') && affectedTasks === 0 ? [`${probe.file}: no task reads it`] : [])]);
        yield* Array.match(findings, { onEmpty: () => Effect.void, onNonEmpty: (refused) => Effect.fail(NxError.of({ _tag: 'Refused', detail: 'edits invalidate tasks their inputs do not declare', findings: refused }, 'cache:invalidation')) });
        const session = yield* NxSession.open('false', context);
        const hits = yield* Effect.forEach(
            probes.filter((probe) => Predicate.isTagged(probe, 'LeafSource')).filter(({ project }) => Option.match(Schema.decodeUnknownOption(Platforms)(graph.nodes[project]?.data.metadata?.['platforms']), { onNone: Function.constTrue, onSome: (platforms) => platforms.includes(platform) })),
            Effect.fnUntraced(function* ({ project, ecosystem }) {
                const name = `cache:hit:${ecosystem}`;
                const [target] = yield* Array.findFirst(Record.toEntries(graph.nodes[project]?.data.targets ?? {}).toSorted(Order.mapInput(Order.String, ([key]) => key)), ([key, { cache, executor }]) => cache === true && executor !== 'nx:noop' && /^(?:check|build)(?:--|$)/u.test(key)).pipe(
                    Effect.fromOption(() => NxError.of({ _tag: 'Missing', expected: `cacheable build or check of ${project}` }, name)),
                );
                const args = ['run', `${project}:${target}`];
                yield* session.run(args);
                const { benchmark, output } = yield* session.measure({ name, args });
                return yield* CACHED.test(output) ? Effect.succeed(benchmark) : Effect.fail(NxError.of({ _tag: 'Mismatch', field: 'task outcome', expected: 'every task read from the cache', actual: output }, name));
            }),
        );
        return [
            {
                name: 'cache:invalidation',
                metrics: Record.fromIterableWith(results, ({ probe, cacheHitRatePct }) => ['ecosystem' in probe ? `${probe._tag}:${probe.ecosystem}` : probe._tag, { samples: [cacheHitRatePct] as const, unit: '%', polarity: 'higher' as const, budget: 'ceiling' as const }]),
            },
            ...hits,
        ];
    }, Effect.scoped),
    batch: Effect.fnUntraced(function* (context: Context) {
        const session = yield* NxSession.open('false', context);
        return yield* Effect.forEach(
            Record.toEntries(BATCHED),
            Effect.fnUntraced(function* ([executor, { target, limit }]) {
                const name = `batch:${executor}`;
                const projects = Record.values(context.graph.nodes)
                    .filter(({ data }) => data.root !== '.' && data.targets?.[target]?.executor === executor && data.tags?.includes('docker') !== true && data.metadata?.['host'] === undefined)
                    .map(Struct.get('name'))
                    .toSorted(Order.String)
                    .slice(0, context.mode === 'smoke' ? 3 : limit);
                const args = ['run-many', '--batch', `--targets=${target}`, `--projects=${projects.join(',')}`];
                yield* session.run(args);
                const { benchmark, reports } = yield* session.measure({ name, args: [...args, '--skip-nx-cache', '--exclude-task-dependencies'], runs: 5 });
                const batches = reports.map(({ entries }) => entries.filter((entry) => entry.name === 'TaskOrchestrator-run-batch').length);
                return yield* Array.isReadonlyArrayNonEmpty(batches) && !batches.includes(0)
                    ? Effect.succeed({ ...benchmark, metrics: { ...benchmark.metrics, batches: { samples: batches, budget: 'ceiling' as const }, projects: { samples: [projects.length] as const, polarity: 'higher' as const, budget: 'ceiling' as const } } })
                    : Effect.fail(NxError.of({ _tag: 'Missing', expected: `batch of ${projects.length} ${target} tasks` }, name));
            }),
        );
    }, Effect.scoped),
    conformance: Effect.fnUntraced(function* (context: Context) {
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
                        try: () => conformanceRulesRunner({ tree, projectGraph: context.graph, fileMapCache, loadedRules: [rule], applyFixGenerators: false }),
                        catch: NxError.from({ _tag: 'Refused', detail: 'conformance rule threw' }, rule.ruleModule.name),
                    }).pipe(Effect.flatMap(({ ruleResults: [result] }) => Effect.fromNullishOr(result)));
                    yield* evaluate;
                    const results = yield* Effect.all(Array.makeBy(context.mode === 'smoke' ? 1 : 5, () => evaluate));
                    return {
                        name: `conformance:${rule.ruleModule.name}`,
                        metrics: {
                            wall_ns: { samples: Array.map(results, ({ runnerData }) => runnerData.executionTimeMs * 1e6), unit: 'ns', budget: 'latency' as const },
                            violations: { samples: Array.map(results, ({ details }) => details.violations.length), budget: 'zero-tolerance' as const },
                        },
                    };
                }),
            )),
        ];
    }, Effect.scoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { suites };
