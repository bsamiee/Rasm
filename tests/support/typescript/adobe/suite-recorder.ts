import { join } from 'node:path';
import { Sample } from '@rasm/nx/benchmark/sample';
import { Suite } from '@rasm/nx/benchmark/suite';
import { Array, Cause, Effect, HashMap, Option, Order, Record, Ref, Result, Struct } from 'effect';
import type { ClockSample } from '#/adobe/clock-sample';
import { isSmoke } from '#/adobe/smoke';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ARTIFACT_DIR = join(import.meta.dirname, '../../../../.artifacts/bench/adobe');

// --- [OPERATIONS] ----------------------------------------------------------------------

const series = (samples: readonly number[], metric: string, unit?: string) =>
    Array.isReadonlyArrayNonEmpty(samples) ? Result.succeed({ samples, ...(unit === undefined ? {} : { unit }), polarity: Suite.inferPolarity(metric), budget: metric.includes('slope') || metric.includes('bytes') ? ('ceiling' as const) : ('latency' as const) }) : Result.failVoid;

// --- [SERVICES] ------------------------------------------------------------------------

class SuiteRecorder {
    readonly #entries = Ref.makeUnsafe(HashMap.empty<string, Suite['benchmarks'][number]>());
    readonly #suite: string;
    readonly #host: NonNullable<Suite['host']>;

    constructor(suite: string, host: NonNullable<Suite['host']>) {
        this.#suite = suite;
        this.#host = host;
    }

    capture(sample: ClockSample): { readonly recorder: SuiteRecorder; readonly sample: ClockSample } {
        return { recorder: this, sample };
    }

    add(name: string, measured: readonly ClockSample[]) {
        return Effect.gen({ self: this }, function* () {
            const digests = Array.dedupe(measured.map(Struct.get('digest')));
            if (digests.length !== 1) {
                return yield* new Cause.IllegalArgumentError(`Benchmark "${name}" returned absent or differing digests: ${digests.join(' != ')}`);
            }
            const digest = yield* Array.head(digests).pipe(Effect.fromOption);
            const clocks = {
                wall_ms: measured.map(Struct.get('outerMs')),
                local_compile_ms: measured.flatMap((sample) => Array.fromNullishOr(sample.localCompileMs)),
                host_ms: measured.flatMap((sample) => Array.fromNullishOr(sample.hostMs)),
                rpc_and_server_ms: measured.flatMap((sample) => Array.fromNullishOr(sample.rpcAndServerMs)),
            };
            const base = Record.filterMap(clocks, (samples, key) => series(samples, key, 'ms'));
            const keys = Array.dedupe(measured.flatMap(({ extras }) => Record.keys(extras)));
            const extra = Record.filterMap(
                Record.fromIterableWith(keys, (key) => [key, measured.flatMap((sample) => Option.toArray(Record.get(sample.extras, key)))] as const),
                (samples, key) => series(samples, key),
            );
            if (Record.values({ ...base, ...extra }).some(({ samples }) => samples.length !== measured.length)) {
                return yield* new Cause.IllegalArgumentError(`Benchmark "${name}" did not produce every metric for every invocation`);
            }
            yield* Ref.update(this.#entries, (entries) => HashMap.set(entries, name, { name, digest, metrics: { ...base, ...extra } }));
        });
    }

    digest(name: string, expected?: string) {
        return this.#entries.pipe(
            Ref.getUnsafe,
            HashMap.get(name),
            Option.flatMap((entry) => Option.fromUndefinedOr(entry.digest)),
            Option.filter((actual) => actual.length > 0 && (expected === undefined || actual === expected)),
            Option.getOrThrowWith(() => new Cause.IllegalArgumentError(`Benchmark "${name}" digest missing or unequal to ${expected ?? 'nonempty digest'}`)),
        );
    }

    sensitivity({ easy, hard, minRatio, metric = 'host_ms' }: { readonly easy: string; readonly hard: string; readonly minRatio: number; readonly metric?: 'wall_ms' | 'host_ms' | 'rpc_and_server_ms' }) {
        const entries = Ref.getUnsafe(this.#entries);
        const getMetric = (name: string) => HashMap.get(entries, name).pipe(Option.flatMap(({ metrics }) => Record.get(metrics, metric)));
        const pair = Option.all({ easy: getMetric(easy), hard: getMetric(hard) }).pipe(Option.getOrThrowWith(() => new Cause.IllegalArgumentError(`Sensitivity pair missing recorded metric (${easy} vs ${hard})`)));
        const stats = Sample.of(pair.easy.samples).compare(Sample.of(pair.hard.samples));
        const ratio = stats.baselineMedian > 0 ? stats.candidateMedian / stats.baselineMedian : 0;
        return isSmoke()
            ? Option.none()
            : Option.some(
                  Option.liftPredicate({ pValue: stats.pValue, ratio }, ({ pValue, ratio: measured }) => stats.shift > 0 && pValue < 0.01 && measured >= minRatio).pipe(
                      Option.getOrThrowWith(() => new Cause.IllegalArgumentError(`Sensitivity pair "${easy}" vs "${hard}" failed separation: p=${stats.pValue.toExponential(2)}, ratio=${ratio.toFixed(2)} (required p < 0.01, ratio >= ${minRatio})`)),
                  ),
              );
    }

    flush() {
        const path = join(ARTIFACT_DIR, `${this.#suite}.json`);
        return Ref.get(this.#entries).pipe(Effect.flatMap((entries) => new Suite({ ecosystem: 'adobe', suite: this.#suite, host: this.#host, benchmarks: entries.pipe(HashMap.values, Array.fromIterable, Array.sort(Order.mapInput(Order.String, (entry: Suite['benchmarks'][number]) => entry.name))) }).writeAtomic(path)));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SuiteRecorder };
