import { Array, Effect, Iterable, Number, Schema } from 'effect';
import { Sample } from '#/sample';

// --- [VALUES] --------------------------------------------------------------------------

const LEAST_PAIRS = 6;
const TAIL_SAMPLES = 100;

// --- [TYPES] ---------------------------------------------------------------------------

const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const threshold = <S extends typeof Schema.Finite>(schema: S, fallback: number, description: string) => schema.annotate({ description, default: fallback }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(fallback)), Schema.withConstructorDefault(Effect.succeed(fallback)));

class Thresholds extends Schema.Class<Thresholds, { readonly brand: unique symbol }>('Thresholds')({
    alpha: threshold(Schema.Finite.check(Schema.isGreaterThan(0), Schema.isLessThan(1)), 0.05, 'Two-sided significance level after Benjamini-Hochberg adjustment'),
    minDeltaRatio: threshold(NonNegative, 0.05, 'Minimum relative regression in paired timing'),
    instructionMinDeltaRatio: Schema.optionalKey(NonNegative).annotate({ description: 'Maximum tolerated relative rise in retired instructions, minDeltaRatio where unset' }),
    noiseFloorNs: threshold(NonNegative, 500, 'Absolute nanosecond noise floor for paired time metrics'),
    tailRatio: threshold(NonNegative, 0.1, 'Maximum tolerated relative rise in paired P90, with 0 judging none'),
    allocTolerance: threshold(NonNegative, 0.05, 'Relative tolerance for sampled counts'),
    allocToleranceBytes: threshold(NonNegative, 0, 'Additional absolute tolerance for sampled byte counts'),
    minResidency: threshold(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })), 0.98, 'Least share of its cycles a residency metric spends on performance cores'),
}) {
    hasTail(rounds: readonly (readonly number[])[]): boolean {
        return this.tailRatio > 0 && rounds.every(({ length }) => length >= TAIL_SAMPLES);
    }

    resolves(tests: number, { pairs = Infinity, resolution = 0 }: { readonly pairs?: number; readonly resolution?: number }): boolean {
        return pairs >= LEAST_PAIRS && resolution < this.alpha / tests;
    }

    pairs({ timing = 0, sampled = 0, observations = 1 }: { readonly timing?: number; readonly sampled?: number; readonly observations?: number }): number {
        const limit = this.alpha / (timing + sampled);
        const processes = Iterable.size(Iterable.takeWhile(Iterable.range(1), (size) => Sample.resolution(size, size) >= limit)) + 1;
        return Array.max([1, timing > 0 ? Number.max(LEAST_PAIRS, Math.floor(Math.log2(2 / limit)) + 1) : 0, sampled > 0 ? Math.ceil(processes / observations) : 0], Number.Order);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Thresholds };
