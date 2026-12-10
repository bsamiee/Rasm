import { join, relative } from 'node:path';
import { run } from '@rasm/process/child/run';
import { Array, Boolean, Effect, FileSystem, Option, Order, Record, Result, Schema, UndefinedOr } from 'effect';
import { Policy } from '#/benchmark/policy';
import { Suite } from '#/benchmark/suite';
import { NxError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const IS_LOOSENED = { lower: (prior: number, updated: number) => updated > prior, higher: (prior: number, updated: number) => updated < prior } as const;

// --- [MODELS] --------------------------------------------------------------------------

class Ratchet extends Schema.Class<Ratchet, { readonly brand: unique symbol }>('Ratchet')({
    root: Schema.NonEmptyString,
    force: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false)), Schema.withConstructorDefault(Effect.succeed(false))),
    policy: Schema.optionalKey(Policy),
}) {
    // --- [VALIDATORS]

    static readonly reconcileSuites = (prior: Suite, updated: Suite, policy?: Policy): Result.Result<{ readonly suite: Suite; readonly retained: readonly string[] }, Array.NonEmptyReadonlyArray<string>> => {
        const { errored, missingBenchmarks, missingMetrics, paired } = prior.align(updated);
        const structural = [
            ...errored.map(({ benchmark, message }) => `${benchmark}: cannot ratchet baseline from errored or skipped benchmark (${message})`),
            ...missingBenchmarks.map((name) => `${name}: removed benchmark from baseline`),
            ...missingMetrics.map(({ benchmark, metric }) => `${benchmark} [${metric}]: removed metric from baseline`),
        ];
        return UndefinedOr.match(policy, {
            onUndefined: () => {
                const findings = [...structural, ...paired.flatMap(loosenedFindings)];
                return Array.isReadonlyArrayNonEmpty(findings) ? Result.fail(findings) : Result.succeed({ suite: updated, retained: Array.empty<string>() });
            },
            onDefined: (definedPolicy) => {
                const evaluation = definedPolicy.evaluateSuite(prior, updated);
                const findings = [...structural, ...evaluation.regressed.map(Policy.formatComparison)];
                return Array.match(findings, {
                    onNonEmpty: Result.fail,
                    onEmpty: () => {
                        const retainedEntries = Array.zip(paired, evaluation.comparisons).flatMap(([pair, { status }]) =>
                            status !== 'improved' && Array.isReadonlyArrayNonEmpty(loosenedFindings(pair)) ? [[`${pair.benchmark}\0${pair.metric}`, { label: `${pair.benchmark} [${pair.metric}]`, series: pair.baseline }] as const] : [],
                        );
                        const retainedMap = Record.fromEntries(retainedEntries);
                        return Result.succeed({
                            suite: Array.isReadonlyArrayEmpty(retainedEntries)
                                ? updated
                                : new Suite({
                                      ...updated,
                                      benchmarks: updated.benchmarks.map((entry) => ({
                                          ...entry,
                                          metrics: Record.map(entry.metrics, (series, metric) => retainedMap[`${entry.name}\0${metric}`]?.series ?? series),
                                      })),
                                  }),
                            retained: retainedEntries.map(([, { label }]) => label),
                        });
                    },
                });
            },
        });
    };

    // --- [GIT_OPERATIONS]

    updateSuite(filePath: string, candidate: Suite) {
        const { root, force, policy } = this;
        return Effect.gen(function* () {
            const prior = yield* run(['git', 'show', `HEAD:${relative(root, filePath).replaceAll('\\', '/')}`], { cwd: root }).pipe(
                Effect.matchEffect({
                    onFailure: () => Suite.read(filePath),
                    onSuccess: ({ stdout }) => Suite.decode(stdout, `HEAD:${filePath}`).pipe(Effect.asSome),
                }),
            );
            const reconciliation = Boolean.match(force, {
                onTrue: () => Result.succeed({ suite: candidate, retained: Array.empty<string>() }),
                onFalse: () =>
                    Option.match(prior, {
                        onNone: () =>
                            Array.match(candidate.erroredEntries(), {
                                onEmpty: () => Result.succeed({ suite: candidate, retained: Array.empty<string>() }),
                                onNonEmpty: (errored) => Result.fail(Array.map(errored, ({ benchmark, message }) => `${benchmark}: cannot record baseline from errored or skipped benchmark (${message})`)),
                            }),
                        onSome: (held) => Ratchet.reconcileSuites(held, candidate, policy),
                    }),
            });
            const { suite, retained } = yield* Effect.fromResult(reconciliation).pipe(Effect.mapError((findings) => NxError.of({ _tag: 'Refused', detail: 'floor-guard rejected loosened benchmark baseline', findings }, filePath)));
            yield* suite.writeAtomic(filePath);
            return { filePath, forced: force, updated: true, retained };
        });
    }

    guardDirectory<T, A, E, R, EDecode = NxError>(spec: {
        readonly directory: string;
        readonly suffix: string;
        readonly decode: (text: string, origin: string) => Effect.Effect<T, EDecode>;
        readonly validate: (snapshots: { readonly committed: Record.ReadonlyRecord<string, T>; readonly prior: Record.ReadonlyRecord<string, T>; readonly updated: Record.ReadonlyRecord<string, T> }) => readonly string[];
        readonly update: Effect.Effect<A, E, R>;
    }) {
        const { root, force } = this;
        const { directory, suffix, decode, validate, update } = spec;
        const decodeMap = (raw: Record.ReadonlyRecord<string, string>, origin: string) => Effect.forEach(Record.toEntries(raw), ([file, text]) => Effect.map(decode(text, `${origin}${file}`), (parsed) => [file, parsed] as const), { concurrency: 'unbounded' }).pipe(Effect.map(Record.fromEntries));
        return Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const rel = relative(root, directory).replaceAll('\\', '/');
            const [treeSpec, showPrefix] = rel === '' || rel === '.' ? (['HEAD', 'HEAD:'] as const) : ([`HEAD:${rel}`, `HEAD:${rel}/`] as const);
            const committedRaw = yield* run(['git', 'ls-tree', '-z', treeSpec], { cwd: root }).pipe(
                Effect.map(({ stdout }) =>
                    stdout.split('\0').flatMap((entry) => {
                        const [meta = '', file = ''] = entry.split('\t');
                        return meta.includes(' blob ') && file.endsWith(suffix) ? [file] : [];
                    }),
                ),
                Effect.orElseSucceed(Array.empty<string>),
                Effect.flatMap(Effect.forEach((file) => run(['git', 'show', `${showPrefix}${file}`], { cwd: root }).pipe(Effect.map(({ stdout }) => [file, stdout] as const)), { concurrency: 'unbounded' })),
                Effect.map(Record.fromEntries),
            );
            const priorDisk = yield* readDiskFiles(directory, suffix);
            const value = yield* update;
            const updatedDisk = yield* readDiskFiles(directory, suffix);
            const violations = yield* Boolean.match(force, {
                onTrue: () => Effect.succeed(Array.empty<string>()),
                onFalse: () => Effect.all({ committed: decodeMap(committedRaw, 'HEAD:'), prior: decodeMap(priorDisk, `${directory}/`), updated: decodeMap(updatedDisk, `${directory}/`) }, { concurrency: 'unbounded' }).pipe(Effect.map(validate)),
            });
            yield* Option.liftPredicate(violations, Array.isReadonlyArrayNonEmpty).pipe(
                Option.map(
                    Effect.fnUntraced(function* (findings) {
                        yield* Effect.when(fs.makeDirectory(directory, { recursive: true }), Effect.succeed(!Record.isEmptyReadonlyRecord(priorDisk)));
                        yield* Effect.forEach(Record.toEntries(priorDisk), ([file, text]) => fs.writeFileString(join(directory, file), text), { concurrency: 'unbounded', discard: true });
                        yield* Effect.forEach(Array.difference(Record.keys(updatedDisk), Record.keys(priorDisk)), (file) => fs.remove(join(directory, file), { force: true }), { concurrency: 'unbounded', discard: true });
                        return yield* NxError.of({ _tag: 'Refused', detail: 'floor-guard rejected loosened benchmark thresholds', findings }, directory);
                    }),
                ),
                Effect.transposeOption,
            );
            return value;
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const loosenedFindings = ({ benchmark, metric, baseline, unit, baseSample, candSample }: ReturnType<Suite['align']>['paired'][number]): readonly string[] => {
    const suffix = unit === undefined ? '' : ` ${unit}`;
    return [
        ...(baseline.budget === 'zero-tolerance' && baseSample.max === 0 && candSample.max > 0 ? [`${benchmark} [${metric}]: loosened zero-tolerance baseline from 0 to ${candSample.max}${suffix}`] : []),
        ...(IS_LOOSENED[baseline.polarity](baseSample.median, candSample.median) ? [`${benchmark} [${metric}, prefers ${baseline.polarity}]: loosened baseline median from ${baseSample.median} to ${candSample.median}${suffix}`] : []),
        ...(baseline.polarity === 'lower' && candSample.p90 > baseSample.p90 ? [`${benchmark} [${metric}]: loosened baseline P90 from ${baseSample.p90} to ${candSample.p90}${suffix}`] : []),
    ];
};

const readDiskFiles = Effect.fnUntraced(function* (directory: string, suffix: string) {
    const fs = yield* FileSystem.FileSystem;
    const files = yield* fs.readDirectory(directory).pipe(
        Effect.map((entries) => entries.filter((name) => name.endsWith(suffix)).toSorted(Order.String)),
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())),
    );
    return Record.fromEntries(yield* Effect.forEach(files, (file) => fs.readFileString(join(directory, file)).pipe(Effect.map((text) => [file, text] as const)), { concurrency: 'unbounded' }));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ratchet };
