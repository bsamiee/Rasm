import { join } from 'node:path';
import { Array, Effect, FileSystem, Number, Order, Record, Result, Schema, Struct } from 'effect';
import { NxError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isTimedJsSpan = ({ source, startTime, durationMs }: { readonly startTime?: number; readonly durationMs: number; readonly source?: 'js' | 'native' }): boolean =>
    source !== 'native' && startTime !== undefined && globalThis.Number.isFinite(startTime) && globalThis.Number.isFinite(durationMs) && startTime >= 0 && durationMs >= 0;

const sumByName = (entries: readonly { readonly name: string; readonly durationMs: number }[]) =>
    Record.map(Array.groupBy(entries, Struct.get('name')), (rows) => Number.round(Number.sumAll(rows.map(Struct.get('durationMs')).filter(globalThis.Number.isFinite)), 2));

const peak = (values: readonly number[]) => Number.round(Array.reduce(values.filter(globalThis.Number.isFinite), 0, Number.max), 2);

const pluginTotals = (reports: readonly ProfileReport[], pattern: RegExp) => {
    const renamed = reports.flatMap(({ role, entries }) => entries.filter(({ source, name }) => source === 'js' && pattern.test(name)).map(({ name, durationMs }) => ({ role, name: name.replace(pattern, '$<plugin>'), durationMs })));
    return { ...sumByName(renamed.filter(({ role }) => role !== 'main')), ...sumByName(renamed.filter(({ role }) => role === 'main')) };
};

// --- [MODELS] --------------------------------------------------------------------------

const ProfileEntry = Schema.Struct({
    name: Schema.String,
    durationMs: Schema.Finite,
    source: Schema.Literals(['js', 'native']),
    startTime: Schema.optionalKey(Schema.Finite),
});

class ProfileReport extends Schema.Class<ProfileReport, { readonly brand: unique symbol }>('ProfileReport')({
    pid: Schema.optionalKey(Schema.Int),
    role: Schema.Literals(['main', 'plugin-worker', 'task-worker', 'daemon']),
    command: Schema.optionalKey(Schema.String),
    timestamp: Schema.optionalKey(Schema.String),
    wallClockMs: Schema.Finite,
    entries: Schema.Array(ProfileEntry),
    gc: Schema.optionalKey(Schema.Struct({ totalMs: Schema.Finite, majorMs: Schema.Finite, count: Schema.Int })),
    eventLoopDelay: Schema.optionalKey(Schema.Struct({ p50Ms: Schema.Finite.pipe(Schema.NullOr, Schema.optionalKey), p99Ms: Schema.NullOr(Schema.Finite), maxMs: Schema.Finite.pipe(Schema.NullOr, Schema.optionalKey) })),
}) {
    static readonly mergeIntervals = (intervals: readonly (readonly [start: number, end: number])[]): readonly (readonly [start: number, end: number])[] =>
        Array.reduce(
            intervals.filter(([start, end]) => globalThis.Number.isFinite(start) && globalThis.Number.isFinite(end) && end >= start).toSorted(Order.Tuple([Order.Number, Order.Number])),
            Array.empty<readonly [number, number]>(),
            (merged, [start, end]) =>
                Array.matchRight(merged, {
                    onEmpty: () => [[start, end] as const],
                    onNonEmpty: (init, [lastStart, lastEnd]) => (start <= lastEnd ? [...init, [lastStart, Number.max(lastEnd, end)] as const] : [...merged, [start, end] as const]),
                }),
        );

    static readonly wallClockMs = (entries: readonly { readonly startTime?: number; readonly durationMs: number; readonly source?: 'js' | 'native' }[]): number =>
        Number.sumAll(ProfileReport.mergeIntervals(Array.filterMap(entries, (entry) => (isTimedJsSpan(entry) && entry.startTime !== undefined ? Result.succeed([entry.startTime, entry.startTime + entry.durationMs] as const) : Result.failVoid))).map(([start, end]) => end - start));

    static readonly decode = (text: string, subject = 'profile.json'): Effect.Effect<ProfileReport, NxError> => Schema.decodeEffect(ProfileReportJson)(text).pipe(Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [subject] }, subject)));

    static readonly readDirectory = Effect.fnUntraced(function* (directory: string) {
        const fs = yield* FileSystem.FileSystem;
        const files = yield* fs.readDirectory(directory).pipe(
            Effect.map((names) => names.filter((name) => name.endsWith('.json')).toSorted(Order.String)),
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())),
        );
        return yield* Effect.forEach(files, (file) => fs.readFileString(join(directory, file)).pipe(Effect.flatMap((text) => ProfileReport.decode(text, join(directory, file)))), { concurrency: 'unbounded' });
    });

    static readonly aggregate = (reports: readonly ProfileReport[]) => {
        const main = reports.filter(({ role }) => role === 'main');
        const owned = Array.isReadonlyArrayNonEmpty(main) ? main : reports;
        const ownedJs = owned.flatMap(Struct.get('entries')).filter(({ source }) => source === 'js');
        const allJs = reports.flatMap(Struct.get('entries')).filter(({ source }) => source === 'js');
        const [spans, everywhere] = [sumByName(ownedJs), sumByName(allJs)];
        const gc = reports.flatMap((report) => Array.fromNullishOr(report.gc));
        const reportedWallClockMs = peak(owned.map(Struct.get('wallClockMs')));
        return {
            jsWallClockMs: ownedJs.some(isTimedJsSpan) ? Number.round(ProfileReport.wallClockMs(ownedJs), 2) : reportedWallClockMs,
            reportedWallClockMs,
            codeLoading: spans['code-loading'] ?? 0,
            loadDefaultNxPlugins: spans['loadDefaultNxPlugins'] ?? 0,
            loadSpecifiedNxPlugins: spans['loadSpecifiedNxPlugins'] ?? 0,
            createProjectGraphAsync: spans['createProjectGraphAsync'] ?? 0,
            retrieveProjectConfigurations: spans['createProjectGraphAsync >> retrieve-project-configurations'] ?? 0,
            buildProjectConfigs: spans['build-project-configs'] ?? 0,
            createNodesMerge: spans['createNodes:merge'] ?? 0,
            createDependencies: spans['createDependencies'] ?? 0,
            writeCache: spans['write cache'] ?? 0,
            hashMultipleTasks: everywhere['hashMultipleTasks'] ?? 0,
            taskOrchestratorRunBatch: everywhere['TaskOrchestrator-run-batch'] ?? 0,
            taskExecution: peak(ownedJs.filter(({ name }) => name === 'task-execution').map(Struct.get('durationMs'))),
            batchInvocations: allJs.filter(({ name }) => name === 'TaskOrchestrator-run-batch').length,
            gcTotalMs: Number.round(Number.sumAll(gc.map(Struct.get('totalMs'))), 2),
            gcMajorMs: Number.round(Number.sumAll(gc.map(Struct.get('majorMs'))), 2),
            gcCount: Number.sumAll(gc.map(Struct.get('count'))),
            eldP99Ms: peak(reports.flatMap(({ eventLoopDelay }) => Array.fromNullishOr(eventLoopDelay?.p99Ms))),
            pluginsLoad: pluginTotals(reports, /^Load Nx Plugin: (?<plugin>.+)$/u),
            pluginsCreateNodes: pluginTotals(reports, /^(?<plugin>.+):createNodes$/u),
            nativeSpans: sumByName(reports.flatMap(Struct.get('entries')).filter(({ source }) => source === 'native')),
        };
    };

    intervalWallClockMs(): number {
        return ProfileReport.wallClockMs(this.entries);
    }
}

const ProfileReportJson = Schema.fromJsonString(ProfileReport);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProfileReport };
