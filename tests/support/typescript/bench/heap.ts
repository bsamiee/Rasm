import { getHeapStatistics, startHeapProfile } from 'node:v8';
import { Array, Effect, Number, Schema } from 'effect';
import { BenchEnvironment } from '#/bench/environment';
import { Sampler } from '#/bench/sampler';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROFILE = { sampleInterval: 1, forceGC: true, includeObjectsCollectedByMajorGC: true, includeObjectsCollectedByMinorGC: true } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Profile = Schema.fromJsonString(Schema.Struct({ samples: Schema.Array(Schema.Struct({ size: Schema.Finite, isLive: Schema.Boolean })) }));
const decodeProfile = Schema.decodeEffect(Profile);

// --- [OPERATIONS] ----------------------------------------------------------------------

const profiled = (cycle: Parameters<typeof Sampler.repeat>[0], ops: number) =>
    Effect.promise(async () => {
        BenchEnvironment.collect();
        const external = getHeapStatistics().external_memory;
        using handle = startHeapProfile(PROFILE);
        await Sampler.repeat(cycle, ops);
        const text = handle.stop();
        BenchEnvironment.collect();
        return { text, external: getHeapStatistics().external_memory - external };
    }).pipe(
        Effect.flatMap(({ text, external }) =>
            Effect.map(decodeProfile(text), ({ samples }) => ({
                bytes: Number.sumAll(samples.map(({ size }) => size)),
                count: samples.length,
                live: Number.sumAll(samples.filter(({ isLive }) => isLive).map(({ size }) => size)),
                external,
            })),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const HeapProfiler = {
    measure: (subject: Parameters<Parameters<typeof Sampler.measure>[1]['probe']>[0]) =>
        subject.phase(
            Effect.gen(function* () {
                const empty = Sampler.empty(subject.cycle.mode);
                const ops = subject.batch;
                yield* profiled(subject.cycle, ops);
                const [work, floor, doubled, doubledFloor] = yield* Effect.all([profiled(subject.cycle, ops), profiled(empty, ops), profiled(subject.cycle, 2 * ops), profiled(empty, 2 * ops)]);
                const perOp = (key: 'bytes' | 'count') => Array.map(Array.make((work[key] - floor[key]) / ops, (doubled[key] - doubledFloor[key]) / (2 * ops)), Number.max(0));
                return {
                    alloc_bytes: { samples: perOp('bytes'), unit: 'bytes', polarity: 'lower', budget: 'ceiling' },
                    alloc_count: { samples: perOp('count'), unit: 'count', polarity: 'lower', budget: 'ceiling' },
                    live_bytes: { samples: [Number.max((doubled.live - doubledFloor.live - (work.live - floor.live)) / ops, 0)], unit: 'bytes', polarity: 'lower', budget: 'zero-tolerance' },
                    external_live_bytes: { samples: [Number.max((doubled.external - work.external) / ops, 0)], unit: 'bytes', polarity: 'lower', budget: 'ceiling' },
                } as const;
            }),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { HeapProfiler };
