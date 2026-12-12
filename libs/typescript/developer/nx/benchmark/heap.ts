import { Session } from 'node:inspector/promises';
import { memoryUsage } from 'node:process';
import { getHeapStatistics } from 'node:v8';
import { Cause, Effect, Number, Option, Schedule, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const SamplingReply = Schema.Struct({ profile: Schema.Struct({ samples: Schema.Array(Schema.Struct({ size: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)) })) }) });
const HeapStats = Schema.Struct({ used_heap_size: Schema.Finite, external_memory: Schema.Finite });

class HeapProfiler extends Schema.Class<HeapProfiler, { readonly brand: unique symbol }>('HeapProfiler')({
    churnBytesPerOp: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)),
    retainedBytesPerOp: Schema.Finite,
    externalAndArrayBufferBytes: Schema.Finite,
    retainedArrayBufferBytes: Schema.Finite,
}) {
    static readonly measure = Effect.fnUntraced(function* <E1, E2, R1, R2, R3>(
        {
            before,
            run,
            after,
            clear = Effect.void,
        }: {
            readonly before: Effect.Effect<unknown, E1, R1>;
            readonly run: Effect.Effect<unknown, E2, R2>;
            readonly after: Effect.Effect<void, never, R3>;
            readonly clear?: Effect.Effect<void>;
        },
        ops: number,
    ) {
        const gc = yield* Effect.fromOption(Option.fromUndefinedOr(globalThis.gc), () => new Cause.UnknownError('Benchmark allocation measurement requires --expose-gc'));
        if (!globalThis.Number.isFinite(ops) || ops <= 0) {
            return yield* new Cause.UnknownError('Benchmark allocation measurement requires a positive operation count');
        }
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
        const initial = snapshotHeap();
        const { profile } = yield* Effect.gen(function* () {
            yield* Effect.acquireRelease(before, () => after);
            yield* call(() => session.post('HeapProfiler.startSampling', { samplingInterval: 4096, includeObjectsCollectedByMajorGC: true, includeObjectsCollectedByMinorGC: true }));
            yield* run;
            return yield* call(() => session.post('HeapProfiler.stopSampling')).pipe(Effect.flatMap(Schema.decodeUnknownEffect(SamplingReply)));
        }).pipe(Effect.scoped);
        yield* collect;
        const measured = snapshotHeap();
        return HeapProfiler.make({
            churnBytesPerOp: Number.sumAll(profile.samples.map(({ size }) => size)) / ops,
            retainedBytesPerOp: (measured.usedHeap - initial.usedHeap) / ops,
            externalAndArrayBufferBytes: measured.external - initial.external,
            retainedArrayBufferBytes: measured.arrayBuffers - initial.arrayBuffers,
        });
    }, Effect.scoped);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const call = <A>(operation: () => Promise<A>) => Effect.tryPromise({ try: operation, catch: (cause) => new Cause.UnknownError(cause, 'V8 allocation sampling failed') });

const snapshotHeap = () => {
    const stats = Schema.decodeSync(HeapStats)(getHeapStatistics());
    return { usedHeap: stats.used_heap_size, external: stats.external_memory, arrayBuffers: memoryUsage().arrayBuffers };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { HeapProfiler };
