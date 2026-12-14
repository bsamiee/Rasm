import { relative } from 'node:path';
import { run } from '@rasm/process/child/run';
import { Array, Effect, Option, Record, Result, Schema, Struct } from 'effect';
import { BenchmarkError } from '#/errors';
import { Policy } from '#/policy';
import { Suite } from '#/suite';

// --- [MODELS] --------------------------------------------------------------------------

class Ratchet extends Schema.Class<Ratchet, { readonly brand: unique symbol }>('Ratchet')({
    root: Schema.NonEmptyString,
    force: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false)), Schema.withConstructorDefault(Effect.succeed(false))),
    policy: Policy.pipe(Schema.withConstructorDefault(Effect.sync(() => new Policy({})))),
}) {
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
                        benchmarks: updated.benchmarks.map((entry) => ({ ...entry, metrics: Record.map(entry.metrics, (value, metric) => (series[entry.name]?.has(metric) === true ? (previous[entry.name]?.[metric] ?? value) : value)) })),
                    }),
                    retained: retained.map(({ benchmark, metric }) => `${benchmark} [${metric}]`),
                });
            },
        });
    };

    updateSuite(filePath: string, candidate: Suite) {
        const { root, force, policy } = this;
        return Effect.gen(function* () {
            const prior = yield* force
                ? Effect.succeedNone
                : run(['git', 'show', `HEAD:${relative(root, filePath).replaceAll('\\', '/')}`], { cwd: root }).pipe(Effect.matchEffect({ onFailure: () => Suite.read(filePath), onSuccess: ({ stdout }) => BenchmarkError.decode(Suite.Json, `HEAD:${filePath}`)(stdout).pipe(Effect.asSome) }));
            const { suite, retained } = yield* Option.match(prior, { onNone: () => Result.succeed({ suite: candidate, retained: Array.empty<string>() }), onSome: (held) => Ratchet.reconcileSuites(held, candidate, policy) }).pipe(
                Effect.fromResult,
                Effect.mapError((findings) => BenchmarkError.of({ _tag: 'Refused', detail: 'floor-guard rejected loosened benchmark baseline', findings }, filePath)),
            );
            yield* suite.writeAtomic(filePath);
            return { filePath, forced: force, updated: true, retained };
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ratchet };
