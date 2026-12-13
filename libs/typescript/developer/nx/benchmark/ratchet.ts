import { join, relative } from 'node:path';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Option, Order, Record, Result, Schema, Struct } from 'effect';
import { Policy } from '#/benchmark/policy';
import { Suite } from '#/benchmark/suite';
import { NxError } from '#/errors';
import { NxWorkspace } from '#/workspace';

// --- [MODELS] --------------------------------------------------------------------------

class Ratchet extends Schema.Class<Ratchet, { readonly brand: unique symbol }>('Ratchet')({
    root: Schema.NonEmptyString,
    force: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false)), Schema.withConstructorDefault(Effect.succeed(false))),
    policy: Policy.pipe(Schema.withConstructorDefault(Effect.sync(() => new Policy({})))),
}) {
    // --- [VALIDATORS]

    static readonly reconcileSuites = (prior: Suite, updated: Suite, policy: Policy): Result.Result<{ readonly suite: Suite; readonly retained: readonly string[] }, Array.NonEmptyReadonlyArray<string>> => {
        const evaluation = policy.evaluateSuite(prior, updated);
        const findings = [...evaluation.missing.map((name) => `${name}: removed from baseline`), ...evaluation.incompatible, ...[...evaluation.insufficient, ...evaluation.regressed].map(Policy.formatComparison)];
        return Array.match(findings, {
            onNonEmpty: Result.fail,
            onEmpty: () => {
                const previous = Record.fromIterableWith(prior.benchmarks, ({ name, metrics }) => [name, metrics] as const);
                const retained = evaluation.comparisons.filter(({ status }) => status === 'unchanged');
                const series = Record.map(Array.groupBy(retained, Struct.get('benchmark')), (rows) => new Set(rows.map(Struct.get('metric'))));
                return Result.succeed({
                    suite: new Suite({
                        ...updated,
                        benchmarks: updated.benchmarks.map((entry) => ({
                            ...entry,
                            metrics: Record.map(entry.metrics, (value, metric) => (series[entry.name]?.has(metric) === true ? (previous[entry.name]?.[metric] ?? value) : value)),
                        })),
                    }),
                    retained: retained.map(({ benchmark, metric }) => `${benchmark} [${metric}]`),
                });
            },
        });
    };

    // --- [GIT_OPERATIONS]

    updateSuite(filePath: string, candidate: Suite) {
        const { root, force, policy } = this;
        return Effect.gen(function* () {
            const prior = yield* force
                ? Effect.succeedNone
                : run(['git', 'show', `HEAD:${relative(root, filePath).replaceAll('\\', '/')}`], { cwd: root }).pipe(
                      Effect.matchEffect({
                          onFailure: () => Suite.read(filePath),
                          onSuccess: ({ stdout }) => NxWorkspace.decode(Suite.Json, `HEAD:${filePath}`)(stdout).pipe(Effect.asSome),
                      }),
                  );
            const reconciliation = Option.match(prior, {
                onNone: () => Result.succeed({ suite: candidate, retained: Array.empty<string>() }),
                onSome: (held) => Ratchet.reconcileSuites(held, candidate, policy),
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
            const held = yield* force ? Effect.succeedNone : Effect.all({ committed: decodeMap(committedRaw, 'HEAD:'), prior: decodeMap(priorDisk, `${directory}/`) }, { concurrency: 'unbounded' }).pipe(Effect.asSome);
            const value = yield* update;
            const updatedDisk = yield* readDiskFiles(directory, suffix);
            const violations = yield* held.pipe(
                Option.map((snapshots) => decodeMap(updatedDisk, `${directory}/`).pipe(Effect.map((updated) => validate({ ...snapshots, updated })))),
                Effect.transposeOption,
            );
            yield* Option.filter(violations, Array.isReadonlyArrayNonEmpty).pipe(
                Option.map(
                    Effect.fnUntraced(function* (findings) {
                        yield* Effect.forEach(Record.toEntries(priorDisk), ([file, text]) => fs.makeDirectory(directory, { recursive: true }).pipe(Effect.andThen(fs.writeFileString(join(directory, file), text))), { concurrency: 'unbounded', discard: true });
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

const readDiskFiles = Effect.fnUntraced(function* (directory: string, suffix: string) {
    const fs = yield* FileSystem.FileSystem;
    const files = (yield* NxWorkspace.list(directory)).filter((name) => name.endsWith(suffix)).toSorted(Order.String);
    return Record.fromEntries(yield* Effect.forEach(files, (file) => fs.readFileString(join(directory, file)).pipe(Effect.map((text) => [file, text] as const)), { concurrency: 'unbounded' }));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ratchet };
