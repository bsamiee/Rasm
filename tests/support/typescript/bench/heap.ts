import { Session } from 'node:inspector/promises';
import { memoryUsage } from 'node:process';
import { getHeapStatistics } from 'node:v8';
import { Cause, Effect, Number, Option, Schedule, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const SamplingReply = Schema.Struct({ profile: Schema.Struct({ samples: Schema.Array(Schema.Struct({ size: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)) })) }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const call = <A>(operation: () => Promise<A>) => Effect.tryPromise({ try: operation, catch: (cause) => new Cause.UnknownError(cause, 'V8 allocation sampling failed') });

const snapshot = () => {
    const { used_heap_size, external_memory } = getHeapStatistics();
    return { usedHeap: used_heap_size, external: external_memory, arrayBuffers: memoryUsage().arrayBuffers };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const HeapProfiler = {
    measure: Effect.fnUntraced(function* <E2, R2, E1 = never, R1 = never>(
        {
            before = Effect.void,
            run,
            clear = Effect.void,
        }: {
            readonly before?: Effect.Effect<unknown, E1, R1>;
            readonly run: Effect.Effect<unknown, E2, R2>;
            readonly clear?: Effect.Effect<void>;
        },
        ops: number,
    ) {
        const gc = yield* Effect.fromOption(Option.fromUndefinedOr(globalThis.gc), () => new Cause.UnknownError('Benchmark allocation measurement requires --expose-gc'));
        const collect = clear.pipe(
            Effect.andThen(
                Effect.repeat(
                    Effect.sync(() => {
                        gc();
                    }).pipe(Effect.andThen(Effect.yieldNow)),
                    Schedule.recurs(4),
                ),
            ),
        );
        const session = yield* Effect.acquireRelease(
            Effect.sync(() => {
                const inspector = new Session();
                inspector.connect();
                return inspector;
            }),
            (inspector) => Effect.sync(() => inspector.disconnect()),
        );
        yield* call(() => session.post('HeapProfiler.enable'));
        yield* collect;
        const initial = snapshot();
        const { profile } = yield* Effect.gen(function* () {
            yield* before;
            yield* call(() => session.post('HeapProfiler.startSampling', { samplingInterval: 4096, includeObjectsCollectedByMajorGC: true, includeObjectsCollectedByMinorGC: true }));
            yield* run;
            return yield* call(() => session.post('HeapProfiler.stopSampling')).pipe(Effect.flatMap(Schema.decodeUnknownEffect(SamplingReply)));
        }).pipe(Effect.scoped);
        yield* collect;
        const measured = snapshot();
        return {
            churnBytesPerOp: Number.sumAll(profile.samples.map(({ size }) => size)) / ops,
            retainedBytesPerOp: (measured.usedHeap - initial.usedHeap) / ops,
            externalAndArrayBufferBytes: measured.external - initial.external,
            retainedArrayBufferBytes: measured.arrayBuffers - initial.arrayBuffers,
        };
    }, Effect.scoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { HeapProfiler };
