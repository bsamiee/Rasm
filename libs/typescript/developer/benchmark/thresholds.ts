import { Effect, Iterable, Option, Schema } from 'effect';
import { Sample } from '#/sample';

// --- [TYPES] ---------------------------------------------------------------------------

const Positive = Schema.Int.check(Schema.isGreaterThan(0));
const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));

const withDefault = <S extends typeof Positive | typeof NonNegative>(schema: S, fallback: number, description: string) => schema.annotate({ description, default: fallback }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(fallback)), Schema.withConstructorDefault(Effect.succeed(fallback)));

class Thresholds extends Schema.Class<Thresholds, { readonly brand: unique symbol }>('Thresholds')({
    alpha: withDefault(Schema.Finite.check(Schema.isGreaterThan(0), Schema.isLessThan(1)), 0.05, 'Two-sided significance level after Benjamini-Hochberg adjustment'),
    minPairs: withDefault(Positive, 6, 'Least pairs of rounds a comparison judges times and sampled counts by, raised to the count its significance level needs'),
    minDeltaRatio: withDefault(NonNegative, 0.05, 'Minimum relative regression in paired timing'),
    instructionMinDeltaRatio: Schema.optionalKey(NonNegative).annotate({ description: 'Maximum tolerated relative rise in retired instructions, minDeltaRatio where unset' }),
    noiseFloorNs: withDefault(NonNegative, 500, 'Absolute nanosecond noise floor for paired time metrics'),
    tailRatio: withDefault(NonNegative, 0.1, 'Maximum tolerated relative rise in paired P90, with 0 judging none'),
    tailSamples: withDefault(Positive, 100, 'Least samples every round holds for its P90 to be judged'),
    allocTolerance: withDefault(NonNegative, 0.05, 'Relative tolerance for sampled counts'),
    allocToleranceBytes: withDefault(NonNegative, 0, 'Additional absolute tolerance for sampled byte counts'),
    minResidency: withDefault(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })), 0.98, 'Least share of its cycles a residency metric spends on performance cores'),
}) {
    pairs({ timing = 0, sampled = 0, observations = 1 }: { readonly timing?: number; readonly sampled?: number; readonly observations?: number }): number {
        const tests = timing + sampled;
        const reaches = (resolution: number) => resolution < this.alpha / tests;
        const decides = (pairs: number) => (timing === 0 || reaches(Sample.resolution(pairs))) && (sampled === 0 || reaches(Sample.resolution(pairs * observations, pairs * observations)));
        return Iterable.findFirst(tests === 0 ? [1] : Iterable.range(this.minPairs), decides).pipe(Option.getOrElse(() => 1));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Thresholds };
