import { BenchmarkError } from '@rasm/benchmark/errors';
import { AtelierSession } from '@rasm/testing-adobe/atelier-session';
import { Array, type Cause, Duration, Effect, Formatter, Record, Schema } from 'effect';
import { McpSchema } from 'effect/ai';

// --- [TYPES] ---------------------------------------------------------------------------

const Timed = Schema.Struct({ hostMs: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), digest: Schema.String });
const Viewed = Schema.Struct({ object: Schema.Struct({ width: Schema.Int.check(Schema.isGreaterThan(0)), height: Schema.Int.check(Schema.isGreaterThan(0)) }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const openAtelierSession = Effect.fnUntraced(function* (application: string) {
    const { run, view } = yield* AtelierSession.make(application);
    return {
        run,
        timeScript: (code: string) =>
            run(code, Timed).pipe(
                Effect.timed,
                Effect.map(([wall, { hostMs, digest }]) => ({ durations: { wall_ns: wall, host_ns: Duration.millis(hostMs) }, digest })),
            ),
        timeView: (specifier: string) =>
            Effect.timed(view(specifier)).pipe(
                Effect.flatMap(([wall, { content, structuredContent }]) => Effect.map(Schema.decodeUnknownEffect(Viewed)(structuredContent), ({ object: { width, height } }) => ({ durations: { wall_ns: wall }, digest: `${content.filter(Schema.is(McpSchema.ImageContent)).length} image, ${width / height} wide` }))),
            ),
        measure: (cases: readonly { readonly name: string; readonly timed: Effect.Effect<{ readonly durations: Record.ReadonlyRecord<string, Duration.Duration>; readonly digest: string }, Cause.YieldableError>; readonly expected: string; readonly restore?: Effect.Effect<unknown, Cause.YieldableError> }[]) =>
            Effect.forEach(cases, ({ name, timed, expected, restore = Effect.void }) => {
                const checked = timed.pipe(
                    Effect.tap(() => restore),
                    Effect.filterOrFail(
                        ({ digest }) => digest === expected,
                        ({ digest }) => BenchmarkError.of({ _tag: 'Mismatch', expected, actual: digest }, name),
                    ),
                );
                return checked.pipe(
                    Effect.andThen(Effect.all(Array.makeBy(6, () => checked))),
                    Effect.map((samples) => ({
                        name,
                        digest: expected,
                        metrics: Record.map(
                            Array.groupBy(
                                samples.flatMap(({ durations }) => Record.toEntries(durations)),
                                ([metric]) => metric,
                            ),
                            (entries) => ({ samples: Array.map(entries, ([, duration]) => Duration.toMillis(duration) * 1e6) }),
                        ),
                    })),
                    Effect.catch((error) => Effect.succeed({ name, metrics: {}, error: Formatter.format(error) })),
                );
            }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openAtelierSession };
