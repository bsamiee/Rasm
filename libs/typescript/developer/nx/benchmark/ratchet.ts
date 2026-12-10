import { join, posix, relative } from 'node:path';
import { run } from '@rasm/process/child/run';
import { Array, Boolean, Effect, FileSystem, Option, Order, Predicate, Record, Schema, String } from 'effect';
import { type MetricSeries, Suite } from '#/benchmark/baseline';
import { NxError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXTERNAL_HIGHER_TOKENS = new Set(['throughput', 'bandwidth', 'bw', 'gflops', 'tflops', 'gbps', 'mbps', 'kbps', 'tbps', 'bps', 'fps', 'ipc', 'ops', 'qps', 'rps']);
const EXTERNAL_FAULT_TOKENS = new Set(['error', 'errors', 'exception', 'exceptions', 'alloc', 'allocs', 'allocation', 'allocations', 'fault', 'faults', 'miss', 'misses', 'drop', 'drops', 'gc', 'leak', 'leaks', 'contention']);

const BOUNDS = {
    lower: {
        bound: 'upper',
        combine: (values: Array.NonEmptyReadonlyArray<number>) => Array.min(values, Order.Number),
        relative: (base: number, tolerance: number) => (base * (100 + tolerance)) / 100,
        range: (_min: number, max: number) => max,
        isLoosened: (prior: number, updated: number) => updated > prior,
    },
    higher: {
        bound: 'lower',
        combine: (values: Array.NonEmptyReadonlyArray<number>) => Array.max(values, Order.Number),
        relative: (base: number, tolerance: number) => (base * (100 - tolerance)) / 100,
        range: (min: number, _max: number) => min,
        isLoosened: (prior: number, updated: number) => updated < prior,
    },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

class RelativeOrRange extends Schema.Opaque<RelativeOrRange>()(
    Schema.Struct({
        base: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)).pipe(Schema.optionalKey),
        tolerancePercentage: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 100 })).pipe(Schema.optionalKey),
        min: Schema.Int.pipe(Schema.optionalKey),
        max: Schema.Int.pipe(Schema.optionalKey),
    }).check(
        Schema.makeFilter(({ base, tolerancePercentage, min, max }) => (base === undefined) === (tolerancePercentage === undefined) && (min === undefined) === (max === undefined) && (base !== undefined || min !== undefined) && (min === undefined || max === undefined || min <= max), {
            expected: 'RelativeOrRange threshold with paired base/tolerancePercentage and/or min/max (min <= max)',
        }),
    ),
) {}

const ThresholdEntry = Schema.Union([Schema.Int, RelativeOrRange]);
const ThresholdMap = Schema.Record(Schema.String, ThresholdEntry);
const ThresholdFile = Schema.fromJsonString(ThresholdMap);

// --- [OPERATIONS] ----------------------------------------------------------------------

const inferExternalPolarity = (metric: string): MetricSeries['polarity'] => {
    const tokens = (metric.match(/[A-Z]+(?=[A-Z][a-z]|[^A-Za-z]|$)|[A-Z]?[a-z]+|[0-9]+/gu) ?? []).map((token) => token.toLowerCase());
    if (tokens.some((token) => EXTERNAL_FAULT_TOKENS.has(token))) {
        return 'lower';
    }
    const pairs = Array.window(tokens, 2);
    return tokens.some((token) => EXTERNAL_HIGHER_TOKENS.has(token)) || pairs.some(([a, b]) => EXTERNAL_HIGHER_TOKENS.has(`${a}${b}`) || (a === 'per' && b === 'second')) ? 'higher' : 'lower';
};

const worstAllowed = (entry: typeof ThresholdEntry.Type, polarity: MetricSeries['polarity']): Option.Option<number> => {
    if (Predicate.isNumber(entry)) {
        return Option.some(entry);
    }
    const spec = BOUNDS[polarity];
    const bounds = [...(entry.base !== undefined && entry.tolerancePercentage !== undefined ? [spec.relative(entry.base, entry.tolerancePercentage)] : []), ...(entry.min !== undefined && entry.max !== undefined ? [spec.range(entry.min, entry.max)] : [])];
    return Array.isReadonlyArrayNonEmpty(bounds) ? Option.some(spec.combine(bounds)) : Option.none();
};

const readDiskFiles = Effect.fnUntraced(function* (directory: string, suffix: string) {
    const fs = yield* FileSystem.FileSystem;
    const files = yield* fs.readDirectory(directory).pipe(
        Effect.map((entries) => entries.filter((name) => name.endsWith(suffix)).toSorted(Order.String)),
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())),
    );
    return Record.fromEntries(yield* Effect.forEach(files, (file) => fs.readFileString(join(directory, file)).pipe(Effect.map((text) => [file, text] as const)), { concurrency: 'unbounded' }));
});

const decodeThresholdMap = (raw: Record.ReadonlyRecord<string, string>, origin: string) =>
    Effect.forEach(
        Record.toEntries(raw),
        ([file, text]) =>
            Schema.decodeEffect(ThresholdFile)(text).pipe(
                Effect.mapBoth({
                    onFailure: NxError.from({ _tag: 'Undecodable', files: [`${origin}${file}`] }, `${origin}${file}`),
                    onSuccess: (decoded) => [file, decoded] as const,
                }),
            ),
        { concurrency: 'unbounded' },
    ).pipe(Effect.map(Record.fromEntries));

class Ratchet extends Schema.Class<Ratchet, { readonly brand: unique symbol }>('Ratchet')({
    root: Schema.NonEmptyString,
    force: Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(false))),
}) {
    // --- [VALIDATORS]

    static readonly inferExternalPolarity = inferExternalPolarity;

    static readonly mergeThresholds = (disk: Record.ReadonlyRecord<string, typeof ThresholdMap.Type>, committed: Record.ReadonlyRecord<string, typeof ThresholdMap.Type>) =>
        Record.fromIterableWith(Array.dedupe([...Record.keys(disk), ...Record.keys(committed)]), (file) => [file, { ...disk[file], ...committed[file] }] as const);

    static readonly validateThresholds = (prior: Record.ReadonlyRecord<string, typeof ThresholdMap.Type>, updated: Record.ReadonlyRecord<string, typeof ThresholdMap.Type>): readonly string[] =>
        Record.toEntries(prior).flatMap(([file, priorMetrics]) => {
            const updatedMetrics = updated[file];
            if (updatedMetrics === undefined) {
                return [`${file}: removed threshold baseline file`];
            }
            return Record.toEntries(priorMetrics).flatMap(([metric, priorEntry]) => {
                const updatedEntry = updatedMetrics[metric];
                if (updatedEntry === undefined) {
                    return [`${file} (${metric}): removed metric threshold from baseline`];
                }
                const polarity = inferExternalPolarity(metric);
                const spec = BOUNDS[polarity];
                const [before, after] = [worstAllowed(priorEntry, polarity), worstAllowed(updatedEntry, polarity)];
                const boundFinding = Option.match(before, {
                    onNone: () => [],
                    onSome: (priorLimit) =>
                        Option.match(after, {
                            onNone: () => [`${file} (${metric}): dropped ${spec.bound} bound`],
                            onSome: (updatedLimit) => (spec.isLoosened(priorLimit, updatedLimit) ? [`${file} (${metric}, prefers ${polarity}): loosened threshold from ${priorLimit} to ${updatedLimit}`] : []),
                        }),
                });
                const priorTol = Predicate.isNumber(priorEntry) ? undefined : priorEntry.tolerancePercentage;
                const updatedTol = Predicate.isNumber(updatedEntry) ? undefined : updatedEntry.tolerancePercentage;
                const tolFinding = priorTol !== undefined && updatedTol !== undefined && updatedTol > priorTol ? [`${file} (${metric}): widened tolerancePercentage from ${priorTol}% to ${updatedTol}%`] : [];
                return [...boundFinding, ...tolFinding];
            });
        });

    static readonly validateSuites = (prior: Suite, updated: Suite): readonly string[] => {
        const updatedMap = Record.fromIterableWith(updated.benchmarks, (entry) => [entry.name, entry] as const);
        const errored = updated.erroredEntries().map(({ benchmark, message }) => `${benchmark}: cannot ratchet baseline from errored or skipped benchmark (${message})`);
        const diffs = prior.benchmarks.flatMap((priorEntry) => {
            const updatedEntry = updatedMap[priorEntry.name];
            if (updatedEntry === undefined) {
                return [`${priorEntry.name}: removed benchmark from baseline`];
            }
            return Record.toEntries(priorEntry.metrics).flatMap(([metric, priorSeries]) => {
                const updatedSeries = updatedEntry.metrics[metric];
                if (updatedSeries === undefined) {
                    return [`${priorEntry.name} [${metric}]: removed metric from baseline`];
                }
                const spec = BOUNDS[priorSeries.polarity];
                const { unit, baseSample, candSample } = priorSeries.pairedWith(updatedSeries);
                const suffix = unit === undefined ? '' : ` ${unit}`;
                return [
                    ...(priorSeries.budget === 'zero-tolerance' && baseSample.max === 0 && candSample.max > 0 ? [`${priorEntry.name} [${metric}]: loosened zero-tolerance baseline from 0 to ${candSample.max}${suffix}`] : []),
                    ...(spec.isLoosened(baseSample.median, candSample.median) ? [`${priorEntry.name} [${metric}, prefers ${priorSeries.polarity}]: loosened baseline median from ${baseSample.median} to ${candSample.median}${suffix}`] : []),
                    ...(priorSeries.polarity === 'lower' && candSample.p90 > baseSample.p90 ? [`${priorEntry.name} [${metric}]: loosened baseline P90 from ${baseSample.p90} to ${candSample.p90}${suffix}`] : []),
                ];
            });
        });
        return [...errored, ...diffs];
    };

    // --- [GIT_OPERATIONS]

    updateSuite(filePath: string, candidate: Suite) {
        const { root, force } = this;
        return Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const committed = yield* run(['git', 'show', `HEAD:${relative(root, filePath).replaceAll('\\', '/')}`], { cwd: root }).pipe(
                Effect.map(({ stdout }) => Option.some(stdout)),
                Effect.orElseSucceed(Option.none<string>),
            );
            const disk = yield* fs.readFileString(filePath).pipe(
                Effect.asSome,
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
            );
            const source = committed.pipe(
                Option.map((text) => [`HEAD:${filePath}`, text] as const),
                Option.orElse(() => Option.map(disk, (text) => [filePath, text] as const)),
            );
            const prior = yield* Option.map(source, ([origin, text]) => Suite.decode(text, origin)).pipe(Effect.transposeOption);
            const violations = force
                ? Array.empty<string>()
                : Option.match(prior, {
                      onNone: () => candidate.erroredEntries().map(({ benchmark, message }) => `${benchmark}: cannot record baseline from errored or skipped benchmark (${message})`),
                      onSome: (held) => Ratchet.validateSuites(held, candidate),
                  });
            if (Array.isReadonlyArrayNonEmpty(violations)) {
                return yield* NxError.of({ _tag: 'Refused', detail: 'floor-guard rejected loosened benchmark baseline', findings: violations }, filePath);
            }
            yield* candidate.writeAtomic(filePath);
            return { filePath, forced: force, updated: true };
        });
    }

    guardThresholds<A, E, R>({ directory, suffix = '.p90.json', update }: { readonly directory: string; readonly suffix?: string; readonly update: Effect.Effect<A, E, R> }) {
        const { root, force } = this;
        return Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const rel = relative(root, directory).replaceAll('\\', '/');
            const committed = yield* run(['git', 'ls-tree', '-z', '-r', '--name-only', 'HEAD', '--', rel || '.'], { cwd: root }).pipe(
                Effect.map(({ stdout }) => stdout.split('\0').filter((line) => String.isNonEmpty(line) && line.endsWith(suffix) && !posix.relative(rel, line).includes('/'))),
                Effect.orElseSucceed(Array.empty<string>),
                Effect.flatMap(Effect.forEach((gitPath) => run(['git', 'show', `HEAD:${gitPath}`], { cwd: root }).pipe(Effect.map(({ stdout }) => [posix.relative(rel, gitPath), stdout] as const)), { concurrency: 'unbounded' })),
                Effect.map(Record.fromEntries),
            );
            const priorDisk = yield* readDiskFiles(directory, suffix);
            const value = yield* update;
            const updatedDisk = yield* readDiskFiles(directory, suffix);
            const violations = yield* Boolean.match(force, {
                onTrue: () => Effect.succeed(Array.empty<string>()),
                onFalse: () =>
                    Effect.all([decodeThresholdMap(committed, 'HEAD:'), decodeThresholdMap(priorDisk, `${directory}/`), decodeThresholdMap(updatedDisk, `${directory}/`)], { concurrency: 'unbounded' }).pipe(
                        Effect.map(([committedParsed, priorParsed, updatedParsed]) => Ratchet.validateThresholds(Ratchet.mergeThresholds(priorParsed, committedParsed), updatedParsed)),
                    ),
            });
            if (Array.isReadonlyArrayNonEmpty(violations)) {
                const orphans = Array.difference(Record.keys(updatedDisk), Record.keys(priorDisk));
                yield* Effect.when(fs.makeDirectory(directory, { recursive: true }), Effect.succeed(!Record.isEmptyReadonlyRecord(priorDisk)));
                yield* Effect.all(
                    [Effect.forEach(Record.toEntries(priorDisk), ([file, text]) => fs.writeFileString(join(directory, file), text), { concurrency: 'unbounded', discard: true }), Effect.forEach(orphans, (file) => fs.remove(join(directory, file), { force: true }), { concurrency: 'unbounded', discard: true })],
                    { concurrency: 'unbounded', discard: true },
                );
                return yield* NxError.of({ _tag: 'Refused', detail: 'floor-guard rejected loosened benchmark thresholds', findings: violations }, directory);
            }
            return value;
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ratchet, RelativeOrRange };
