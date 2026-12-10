import type { NxJsonConfiguration, ProjectGraph } from '@nx/devkit';
import { Array, Effect, FileSystem, Number, Option, Order, Record, Schema, String, Struct } from 'effect';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { PerformanceAnalysis } from 'nx/src/tasks-runner/life-cycles/performance-analysis';
import { getThreadPoolSize } from 'nx/src/tasks-runner/task-orchestrator';
import { NxError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

class TaskSpan extends Schema.Class<TaskSpan, { readonly brand: unique symbol }>('TaskSpan')({
    name: Schema.String,
    ph: Schema.Literal('X'),
    ts: Schema.Finite,
    dur: Schema.Finite,
    pid: Schema.optionalKey(Schema.Int),
    tid: Schema.optionalKey(Schema.Union([Schema.Int, Schema.String])),
    cat: Schema.optionalKey(Schema.String),
    args: Schema.Struct({
        target: Schema.Struct({ project: Schema.String, target: Schema.String, configuration: Schema.optionalKey(Schema.String) }),
        status: Schema.Literals(['success', 'failure', 'skipped', 'local-cache-kept-existing', 'local-cache', 'remote-cache', 'stopped']),
        batchId: Schema.optionalKey(Schema.String),
    }),
}) {
    get hasBatchId(): boolean {
        return this.args.batchId !== undefined && String.isNonEmpty(this.args.batchId);
    }

    static readonly extract = (events: readonly unknown[]): readonly TaskSpan[] => events.flatMap((event) => Option.toArray(Schema.decodeUnknownOption(TaskSpan)(event)));

    static readonly decode = (text: string, subject = 'trace.json') =>
        Schema.decodeEffect(TraceEventsJson)(text).pipe(
            Effect.mapBoth({
                onFailure: NxError.from({ _tag: 'Undecodable', files: [subject] }, subject),
                onSuccess: (events) => ({ events, spans: TaskSpan.extract(events) }),
            }),
        );

    static readonly readFile = Effect.fnUntraced(function* (filePath: string) {
        const fs = yield* FileSystem.FileSystem;
        const text = yield* fs.readFileString(filePath).pipe(
            Effect.asSome,
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        );
        return yield* Option.map(text, (content) => TaskSpan.decode(content, filePath)).pipe(Effect.transposeOption);
    });

    static readonly batchSiblings = (spans: readonly TaskSpan[], options?: { readonly graph?: ProjectGraph; readonly batchMode?: boolean; readonly batchExecutors?: ReadonlySet<string> }): Map<string, string[]> => {
        const explicit = Record.values(Array.groupBy(spans.filter((span) => span.hasBatchId), (span) => span.args.batchId ?? '')).map((group) => Array.dedupe(group.map(Struct.get('name'))));
        const executorOf = (span: TaskSpan) => options?.graph?.nodes[span.args.target.project]?.data.targets?.[span.args.target.target]?.executor;
        const unlabelled = spans.filter((span) => !span.hasBatchId && span.tid !== undefined);
        const byTidAndExecutor = Record.values(Array.groupBy(unlabelled, (span) => `${span.tid}\0${executorOf(span) ?? ''}`));
        const inferred = byTidAndExecutor.flatMap((group) => {
            const executor = executorOf(Array.headNonEmpty(group));
            return options?.batchMode === true || (executor !== undefined && options?.batchExecutors?.has(executor) === true)
                ? [Array.dedupe(group.map(Struct.get('name')))]
                : Array.reduce(Array.sortWith(group, Struct.get('ts'), Order.Number), Array.empty<{ readonly start: number; readonly end: number; readonly ids: readonly string[] }>(), (clusters, span) => {
                      const end = span.ts + Number.max(0, span.dur);
                      return Array.matchRight(clusters, {
                          onEmpty: () => [{ start: span.ts, end, ids: [span.name] }],
                          onNonEmpty: (init, last) => (span.ts === last.start || span.ts < last.end ? [...init, { start: last.start, end: Number.max(last.end, end), ids: [...last.ids, span.name] }] : [...clusters, { start: span.ts, end, ids: [span.name] }]),
                      });
                  }).map(({ ids }) => Array.dedupe(ids));
        });
        const pairs = [...explicit, ...inferred].filter((ids) => ids.length > 1).flatMap((group) => group.map((id) => ({ id, siblings: group.filter((other) => other !== id) })));
        return new Map(Record.toEntries(Record.map(Array.groupBy(pairs, Struct.get('id')), (entries) => Array.dedupe(entries.flatMap(Struct.get('siblings'))))));
    };

    static readonly analyze = ({
        events,
        graph,
        nxJson = {},
        batchMode = false,
        batchExecutors,
        skipNxCache = true,
    }: {
        readonly events: readonly unknown[];
        readonly graph: ProjectGraph;
        readonly nxJson?: NxJsonConfiguration;
        readonly batchMode?: boolean;
        readonly batchExecutors?: ReadonlySet<string>;
        readonly skipNxCache?: boolean;
    }) =>
        Option.gen(function* () {
            const spans = yield* Option.liftPredicate(TaskSpan.extract(events), Array.isReadonlyArrayNonEmpty);
            const targets = yield* Option.liftPredicate(
                spans.map(({ args }) => args.target).filter(({ project, target }) => graph.nodes[project]?.data.targets?.[target]?.executor !== undefined),
                Array.isReadonlyArrayNonEmpty,
            );
            const configurations = Array.dedupe(targets.map(Struct.get('configuration')));
            const taskGraph = createTaskGraph(graph, {}, Array.dedupe(targets.map(Struct.get('project'))), Array.dedupe(targets.map(Struct.get('target'))), configurations.length === 1 ? configurations[0] : undefined, {});
            const siblings = TaskSpan.batchSiblings(spans, { graph, batchMode, ...(batchExecutors !== undefined && { batchExecutors }) });
            const resolved = yield* Option.fromNullishOr(
                new PerformanceAnalysis(
                    new Map(spans.map(({ name, ts, dur }) => [name, { startTime: ts / 1000, endTime: (ts + Number.max(0, dur)) / 1000, continuous: false }] as const)),
                    new Map(spans.map(({ name, args }) => [name, args.status] as const)),
                    taskGraph,
                    siblings,
                    getThreadPoolSize({ lifeCycle: {}, ...Struct.pick(nxJson, ['parallel']) }, taskGraph).discrete,
                    { skipNxCache, nxJson },
                ).summary(),
            );
            return {
                criticalPathMs: Number.round(resolved.criticalPathDuration, 2),
                coordinatorOverheadMs: Number.round(resolved.coordinatorOverhead, 2),
                runDurationMs: Number.round(resolved.runDuration, 2),
                overheadMs: Number.round(resolved.overhead, 2),
                recoverableByParallelMs: Number.round(resolved.recoverableByParallel, 2),
                recoverableByMachinesMs: Number.round(resolved.recoverableByMachines, 2),
                cacheHits: resolved.cacheHits,
                cacheableCount: resolved.cacheableCount,
                failedTasks: resolved.failedTasks,
                batchSiblings: Record.fromEntries(siblings.entries()),
                summary: resolved,
            };
        });
}

const TraceEventsJson = Schema.Unknown.pipe(Schema.Array, Schema.fromJsonString);

// --- [EXPORTS] -------------------------------------------------------------------------

export { TaskSpan };
