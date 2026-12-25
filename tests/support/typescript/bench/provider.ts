import { hash } from 'node:crypto';
import process, { arch, execArgv, platform, versions } from 'node:process';
import { inspect } from 'node:util';
import { getHeapStatistics } from 'node:v8';
import { layer } from '@effect/platform-node/NodeFileSystem';
import type { Suite } from '@rasm/benchmark/suite';
import { Array, Effect, FileSystem, Formatter, Option, Schema, Struct } from 'effect';
import { sample } from '#/sampler';

// --- [TYPES] ---------------------------------------------------------------------------

type Pass = Parameters<Parameters<typeof sample<'instructions'>>[1]['probe']>[0];

const Batches = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Int.check(Schema.isGreaterThan(0))));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeBatches = Schema.decodeEffect(Batches);

const nodeProvider = (instructions: Option.Option<() => number | Promise<number>>, probe = async ({ measure }: Pass): Promise<Awaited<ReturnType<Pass['measure']>> & { readonly metrics: Suite['benchmarks'][number]['metrics'] }> => ({ ...(await measure()), metrics: {} })) => {
    const retired = Option.getOrElse(instructions, () => () => 0);
    return {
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
                        digest: (value) => hash('sha256', ArrayBuffer.isView(value) ? new Uint8Array(value.buffer, value.byteOffset, value.byteLength) : inspect(value, { depth: Infinity, maxArrayLength: Infinity, maxStringLength: Infinity, customInspect: false })),
                        counters: async () => ({ instructions: await retired() }),
                        allocated: () => getHeapStatistics().total_allocated_bytes,
                        probe: async (pass) => {
                            const { result, costs, allocation, metrics } = await probe(pass);
                            return {
                                result,
                                metrics: {
                                    ...metrics,
                                    ...(Option.isSome(instructions) && { instructions: { samples: Array.map(costs, Struct.get('instructions')), unit: 'count', polarity: 'lower', budget: 'instructions' } }),
                                    ...(!(pass.cold || pass.isolated) && { alloc_bytes: { samples: [allocation], unit: 'bytes', polarity: 'lower', budget: 'ceiling' } }),
                                },
                            };
                        },
                    }),
                );
                yield* Option.match(file, { onNone: () => Effect.void, onSome: (path) => fs.writeFileString(path, Formatter.formatJson({ ...batches, ...measured.batches })) });
                return measured.results;
            }).pipe(Effect.provide(layer), Effect.runPromise),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { nodeProvider };
