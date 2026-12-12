import { Array, Cause, Effect, Match, Ref, Schema } from 'effect';
import { Bench, hrtimeNowTimestampProvider, type Task } from 'tinybench';
import type { BenchResult, BenchmarkProvider } from 'vitest';
import { ClockSample } from '#/adobe/clock-sample';
import { SuiteRecorder } from '#/adobe/suite-recorder';
import { BenchEnvironment } from '#/bench/environment';

// --- [MODELS] --------------------------------------------------------------------------

class Captured extends Schema.Opaque<Captured>()(Schema.Struct({ recorder: Schema.instanceOf(SuiteRecorder), sample: ClockSample })) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const HostProvider: BenchmarkProvider = {
    run: (group) =>
        Effect.forEach(
            group.registrations,
            Effect.fnUntraced(function* ({ name, fn, fnOpts }) {
                const smoke = BenchEnvironment.isSmoke();
                const samples = yield* Ref.make(Array.empty<Captured>());
                const services = yield* Effect.context<never>();
                const engine = new Bench({
                    name,
                    signal: group.test.context.signal,
                    timestampProvider: hrtimeNowTimestampProvider,
                    time: 0,
                    warmupTime: 0,
                    iterations: smoke ? 1 : Math.max(6, group.options?.iterations ?? 10),
                    warmupIterations: smoke ? 0 : (group.options?.warmupIterations ?? 2),
                    warmup: !smoke && group.options?.warmupIterations !== 0,
                    retainSamples: true,
                    throws: true,
                });
                engine.add(
                    name,
                    () =>
                        Effect.gen(function* () {
                            const raw = yield* Effect.tryPromise({ try: () => Promise.resolve(fn()), catch: (cause) => new Cause.UnknownError(cause, `Benchmark "${name}" failed`) });
                            const capture = yield* Schema.decodeUnknownEffect(Captured)(raw);
                            yield* Ref.update(samples, Array.append(capture));
                            return { overriddenDuration: capture.sample.outerMs };
                        }).pipe(Effect.runPromiseWith(services)),
                    {
                        ...fnOpts,
                        async: true,
                        retainSamples: true,
                        async beforeAll(this: Task, mode) {
                            await Ref.set(samples, []).pipe(Effect.runPromiseWith(services));
                            await fnOpts?.beforeAll?.call(this, mode);
                        },
                    },
                );
                yield* Effect.tryPromise({ try: () => engine.run(), catch: (cause) => new Cause.UnknownError(cause, `Benchmark "${name}" failed`) });
                const task = yield* Array.head(engine.tasks).pipe(Effect.fromOption);
                const result = yield* Match.value(task.result).pipe(
                    Match.when({ state: 'completed' }, (completed): Effect.Effect<BenchResult> => Effect.succeed({ name, ...completed })),
                    Match.orElse(({ state }) => Effect.fail(new Cause.IllegalArgumentError(`Benchmark "${name}" ended in state ${state}`))),
                );
                const recorded = yield* Ref.get(samples);
                const { recorder } = yield* Array.head(recorded).pipe(Effect.fromOption);
                if (recorded.length !== result.latency.samplesCount || recorded.some((entry) => entry.recorder !== recorder)) {
                    return yield* new Cause.IllegalArgumentError(`Benchmark "${name}" has mismatched captured samples`);
                }
                yield* recorder.add(
                    name,
                    recorded.map(({ sample }) => sample),
                );
                return result;
            }),
        ).pipe(Effect.runPromise),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export default HostProvider;
