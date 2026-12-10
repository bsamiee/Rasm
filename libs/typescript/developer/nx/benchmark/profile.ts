import { Array, Effect, FileSystem, Number, Option, Order, Path, Record, Schema, Struct } from 'effect';
import { Interval } from '#/benchmark/interval';

// --- [MODELS] --------------------------------------------------------------------------

const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));

class ProfileReport extends Schema.Opaque<ProfileReport>()(
    Schema.Struct({
        role: Schema.Literals(['main', 'plugin-worker', 'task-worker', 'daemon']),
        wallClockMs: NonNegative,
        entries: Schema.Array(
            Schema.Struct({
                name: Schema.NonEmptyString,
                durationMs: NonNegative,
                source: Schema.Literals(['js', 'native']),
                startTime: Schema.optionalKey(NonNegative),
            }),
        ),
        gc: Schema.optionalKey(Schema.Struct({ totalMs: NonNegative, majorMs: NonNegative, count: Schema.Natural })),
        eventLoopDelay: Schema.optionalKey(Schema.Struct({ p99Ms: Schema.NullOr(NonNegative) })),
    }).pipe(Schema.fromJsonString),
) {
    static readonly aggregate = (profiles: readonly ProfileReport[]) => {
        const main = profiles.filter(({ role }) => role === 'main');
        const owned = Array.isReadonlyArrayNonEmpty(main) ? main : profiles;
        const ownedScripts = scripts(owned);
        const spans = sums(ownedScripts);
        const allScripts = scripts(profiles);
        const everywhere = sums(allScripts);
        const gc = profiles.flatMap((profile) => Array.fromNullishOr(profile.gc));
        return {
            jsWallClockMs: peak(
                owned.map((profile) => {
                    const timed = Array.getSomes(scripts([profile]).map(({ startTime, durationMs }) => Option.flatMap(Option.fromUndefinedOr(startTime), (start) => Interval.fromSpan({ start, duration: durationMs }))));
                    return Array.match(timed, { onEmpty: () => profile.wallClockMs, onNonEmpty: Interval.unionDuration });
                }),
            ),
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
            taskExecution: peak(ownedScripts.filter(({ name }) => name === 'task-execution').map(Struct.get('durationMs'))),
            batchInvocations: allScripts.filter(({ name }) => name === 'TaskOrchestrator-run-batch').length,
            gcTotalMs: Number.round(Number.sumAll(gc.map(Struct.get('totalMs'))), 2),
            gcMajorMs: Number.round(Number.sumAll(gc.map(Struct.get('majorMs'))), 2),
            gcCount: Number.sumAll(gc.map(Struct.get('count'))),
            eldP99Ms: peak(profiles.flatMap(({ eventLoopDelay }) => Array.fromNullishOr(eventLoopDelay?.p99Ms))),
            pluginsLoad: plugins(profiles, /^Load Nx Plugin: (?<plugin>.+)$/u),
            pluginsCreateNodes: plugins(profiles, /^(?<plugin>.+):createNodes$/u),
            pluginsCreateDependencies: plugins(profiles, /^(?<plugin>.+):createDependencies$/u),
            nativeSpans: sums(profiles.flatMap(Struct.get('entries')).filter(({ source }) => source === 'native')),
        };
    };

    static readonly read = Effect.fnUntraced(function* (perfDir: string) {
        const fs = yield* FileSystem.FileSystem;
        const path = yield* Path.Path;
        const entries = yield* fs.readDirectory(perfDir).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
        return yield* Effect.forEach(entries.filter((name) => name.endsWith('.json')).toSorted(Order.String), (name) => fs.readFileString(path.join(perfDir, name)).pipe(Effect.flatMap(Schema.decodeEffect(ProfileReport))), { concurrency: 'unbounded' });
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const sums = (entries: readonly { readonly name: string; readonly durationMs: number }[]) => Record.map(Array.groupBy(entries, Struct.get('name')), (rows) => Number.round(Number.sumAll(rows.map(Struct.get('durationMs'))), 2));
const peak = (values: readonly number[]) => Number.round(Array.reduce(values, 0, Number.max), 2);
const scripts = (profiles: readonly ProfileReport[]) => profiles.flatMap(Struct.get('entries')).filter(({ source }) => source === 'js');

const plugins = (profiles: readonly ProfileReport[], pattern: RegExp) => {
    const renamed = profiles.flatMap(({ role, entries }) => entries.filter(({ source, name }) => source === 'js' && pattern.test(name)).map(({ name, durationMs }) => ({ role, name: name.replace(pattern, '$<plugin>'), durationMs })));
    return { ...sums(renamed.filter(({ role }) => role !== 'main')), ...sums(renamed.filter(({ role }) => role === 'main')) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProfileReport };
