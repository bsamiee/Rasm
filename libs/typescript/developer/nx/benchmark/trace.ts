import type { NxJsonConfiguration, ProjectGraph } from '@nx/devkit';
import { Array, Effect, FileSystem, Number, Option, Record, Schema, Struct } from 'effect';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { PerformanceAnalysis } from 'nx/src/tasks-runner/life-cycles/performance-analysis';
import { getThreadPoolSize } from 'nx/src/tasks-runner/task-orchestrator';
import { Interval } from '#/benchmark/interval';

// --- [MODELS] --------------------------------------------------------------------------

const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));

class TaskSpan extends Schema.Opaque<TaskSpan>()(
    Schema.Struct({
        name: Schema.NonEmptyString,
        ph: Schema.Literal('X'),
        pid: Schema.optionalKey(Schema.Int),
        tid: Schema.optionalKey(Schema.Int),
        ts: NonNegative,
        dur: NonNegative,
        args: Schema.Struct({
            target: Schema.Struct({ project: Schema.String, target: Schema.String, configuration: Schema.optionalKey(Schema.String) }),
            status: Schema.Literals(['success', 'failure', 'skipped', 'local-cache-kept-existing', 'local-cache', 'remote-cache', 'stopped']),
        }),
    }),
) {
    static readonly analyze = (events: readonly unknown[], options: Parameters<typeof analyze>[1]) => analyze(events, options);

    static readonly read = (file: string, options: Parameters<typeof analyze>[1]) =>
        FileSystem.FileSystem.use((fs) => fs.readFileString(file)).pipe(
            Effect.flatMap(Schema.decodeEffect(TraceEventsJson)),
            Effect.map((events) => analyze(events, options)),
        );
}

const TraceMetadata = Schema.Struct({ ph: Schema.Literal('M'), name: Schema.NonEmptyString });
const TraceEvents = Schema.Array(Schema.Union([TaskSpan, TraceMetadata]));
const TraceEventsJson = Schema.Unknown.pipe(Schema.Array, Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const analyze = (events: readonly unknown[], { graph, nxJson = {}, excludeTaskDependencies = false }: { readonly graph: ProjectGraph; readonly nxJson?: NxJsonConfiguration; readonly excludeTaskDependencies?: boolean }) =>
    Schema.decodeUnknownOption(TraceEvents)(events).pipe(
        Option.map(Array.filter((event) => event.ph === 'X')),
        Option.flatMap((spans) => Option.liftPredicate(spans, Array.isReadonlyArrayNonEmpty)),
        Option.flatMapNullishOr((spans) => {
            const configured = spans.map(({ args }) => args.target).filter(({ project, target }) => graph.nodes[project]?.data.targets?.[target]?.executor !== undefined);
            const configurations = Array.dedupe(configured.map(Struct.get('configuration')));
            const taskGraph = createTaskGraph(graph, {}, Array.dedupe(configured.map(Struct.get('project'))), Array.dedupe(configured.map(Struct.get('target'))), configurations.length === 1 ? configurations[0] : undefined, {}, excludeTaskDependencies);
            const batchSiblings = new Map(
                Record.values(Array.groupBy(spans, ({ pid = 0, tid = 0 }) => `${pid}:${tid}`)).flatMap((lane) =>
                    Interval.clusterOverlapping(lane, ({ ts, dur }) => Interval.fromSpan({ start: ts, duration: dur }))
                        .filter((cluster) => cluster.length > 1)
                        .flatMap((cluster) => {
                            const names = Array.dedupe(cluster.map(Struct.get('name')));
                            return names.map((name) => [name, names.filter((other) => other !== name)] as const);
                        }),
                ),
            );
            return new PerformanceAnalysis(
                new Map(spans.map(({ name, ts, dur }) => [name, { startTime: ts / 1000, endTime: (ts + dur) / 1000, continuous: false }] as const)),
                new Map(spans.map(({ name, args }) => [name, args.status] as const)),
                taskGraph,
                batchSiblings,
                getThreadPoolSize({ lifeCycle: {}, ...Struct.pick(nxJson, ['parallel']) }, taskGraph).discrete,
                { skipNxCache: true, nxJson },
            ).summary();
        }),
        Option.map(({ criticalPathDuration, coordinatorOverhead, runDuration, overhead, cacheHits, cacheableCount }) => ({
            criticalPathMs: Number.round(criticalPathDuration, 2),
            coordinatorOverheadMs: Number.round(coordinatorOverhead, 2),
            runDurationMs: Number.round(runDuration, 2),
            overheadMs: Number.round(overhead, 2),
            cacheHits,
            cacheableCount,
        })),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { TaskSpan };
