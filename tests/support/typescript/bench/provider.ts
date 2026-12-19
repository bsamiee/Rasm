import { dirname, isAbsolute, sep } from 'node:path';
import process, { arch, execArgv, platform, versions } from 'node:process';
import { fileURLToPath } from 'node:url';
import { inspect } from 'node:util';
import { getHeapStatistics, startHeapProfile } from 'node:v8';
import { layer } from '@effect/platform-node/NodeFileSystem';
import { Effect, FileSystem, Formatter, Option, Schema } from 'effect';
import { sample } from '#/sampler';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HEAP_PROFILE = { sampleInterval: 1, forceGC: true, includeObjectsCollectedByMajorGC: true, includeObjectsCollectedByMinorGC: true } as const;

// --- [MODELS] --------------------------------------------------------------------------

const decodeBatches = Schema.decodeEffect(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Int.check(Schema.isGreaterThan(0)))));

class Frame extends Schema.Class<Frame, { readonly brand: unique symbol }>('Frame')({ id: Schema.Int, callFrame: Schema.Struct({ url: Schema.String }), children: Schema.Array(Schema.suspend((): Schema.Codec<Frame, unknown> => Frame)) }) {
    static readonly #harness = [import.meta.dirname, dirname(fileURLToPath(import.meta.resolve('tinybench')))].map((folder) => `${folder}${sep}`);

    measured(inherited = false): Iterable<number> {
        const { url } = this.callFrame;
        const path = url.startsWith('file:') ? fileURLToPath(url) : url;
        const counts = isAbsolute(path) ? !Frame.#harness.some((folder) => path.startsWith(folder)) : inherited;
        return Iterator.concat(
            counts ? [this.id] : [],
            this.children.values().flatMap((child) => child.measured(counts)),
        );
    }
}

const decodeProfile = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ head: Frame, samples: Schema.Array(Schema.Struct({ nodeId: Schema.Int, size: Schema.Finite, isLive: Schema.Boolean })) })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const heap = async (work: () => Promise<unknown>) => {
    globalThis.gc?.();
    const before = getHeapStatistics().external_memory;
    using profile = startHeapProfile(HEAP_PROFILE);
    await work();
    const { head, samples } = decodeProfile(profile.stop());
    const measured = new Set(head.measured());
    const totals = samples
        .values()
        .filter(({ nodeId }) => measured.has(nodeId))
        .reduce(({ bytes, count, live }, { size, isLive }) => ({ bytes: bytes + size, count: count + 1, live: live + (isLive ? size : 0) }), { bytes: 0, count: 0, live: 0 });
    globalThis.gc?.();
    return { ...totals, external: getHeapStatistics().external_memory - before };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const nodeProvider = (probe: Parameters<typeof sample>[1]['probe'] = async ({ time }) => ({ ...(await time()), metrics: {} })) => ({
    run: (group: Parameters<typeof sample>[0]) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const file = Option.fromUndefinedOr(process.env['BENCH_BATCHES']);
            const batches = yield* Option.match(file, {
                onNone: () => Effect.succeed({}),
                onSome: (path) =>
                    fs.readFileString(path).pipe(
                        Effect.flatMap(decodeBatches),
                        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed({})),
                    ),
            });
            const measured = yield* Effect.promise(() =>
                sample(group, {
                    batchMs: 0.1,
                    batches,
                    host: { platform, arch, nodeVersion: versions.node, v8Version: versions.v8, runtimeFlags: execArgv },
                    format: (value) => inspect(value, { depth: Infinity, maxArrayLength: Infinity, maxStringLength: Infinity, customInspect: false }),
                    probe: async (workload) => {
                        const { result, metrics } = await probe(workload);
                        await workload.read(heap, 1);
                        await workload.read(heap, 1);
                        const once = await workload.read(heap, 1);
                        const twice = await workload.read(heap, 2);
                        const retained = (key: 'live' | 'external') => (workload.isolated ? Math.max(once[key], twice[key]) : Math.max(2 * twice[key] - once[key], 0));
                        return {
                            result,
                            metrics: {
                                ...metrics,
                                alloc_bytes: { samples: [once.bytes, twice.bytes], unit: 'bytes', polarity: 'lower', budget: 'ceiling' },
                                alloc_count: { samples: [once.count, twice.count], unit: 'count', polarity: 'lower', budget: 'ceiling' },
                                live_bytes: { samples: [retained('live')], unit: 'bytes', polarity: 'lower', budget: 'zero-tolerance' },
                                external_live_bytes: { samples: [retained('external')], unit: 'bytes', polarity: 'lower', budget: 'ceiling' },
                            },
                        };
                    },
                }),
            );
            yield* Option.match(file, { onNone: () => Effect.void, onSome: (path) => fs.writeFileString(path, Formatter.formatJson({ ...batches, ...measured.batches })) });
            return measured.results;
        }).pipe(Effect.provide(layer), Effect.runPromise),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { nodeProvider };
