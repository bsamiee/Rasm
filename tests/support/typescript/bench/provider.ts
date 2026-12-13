import { platform } from 'node:process';
import { inspect } from 'node:util';
import { layer } from '@effect/platform-node/NodeFileSystem';
import { Effect, FileSystem, Formatter, Option, Schema } from 'effect';
import type { BenchmarkProvider } from 'vitest';
import { Counters } from '#/bench/counters';
import { BenchEnvironment } from '#/bench/environment';
import { HeapProfiler } from '#/bench/heap';
import { Sampler } from '#/bench/sampler';

// --- [CONSTANTS] -----------------------------------------------------------------------

const COUNTED = platform === 'darwin';

// --- [OPERATIONS] ----------------------------------------------------------------------

const batchFile = Option.fromUndefinedOr(BenchEnvironment.batches());
const decodeBatches = Schema.decodeEffect(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Int.check(Schema.isGreaterThan(0)))));

const readBatches = FileSystem.FileSystem.use((fs) =>
    Option.match(batchFile, {
        onNone: () => Effect.succeed({}),
        onSome: (file) =>
            fs.readFileString(file).pipe(
                Effect.flatMap(decodeBatches),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed({})),
            ),
    }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const provider: BenchmarkProvider = {
    run: (group) =>
        Effect.gen(function* () {
            const smoke = BenchEnvironment.isSmoke();
            const held = yield* readBatches;
            const measured = yield* Sampler.measure(group, {
                smoke,
                batches: held,
                format: (value) => inspect(value, { depth: Infinity, maxArrayLength: Infinity, maxStringLength: Infinity, customInspect: false }),
                probe: (subject) => (timing) => Effect.zipWith(COUNTED ? Counters.probe(subject)(timing) : Sampler.bare(timing), HeapProfiler.measure(subject), ([value, counted], metrics) => [value, { host: counted.host, metrics: { ...counted.metrics, ...metrics } }] as const),
            });
            yield* FileSystem.FileSystem.use((fs) => Option.match(smoke ? Option.none() : batchFile, { onNone: () => Effect.void, onSome: (file) => fs.writeFileString(file, Formatter.formatJson({ ...held, ...measured.batches })) }));
            yield* Sampler.record(group, { ...measured, host: BenchEnvironment.host() });
            return measured.results;
        }).pipe(Effect.provide(layer), Effect.runPromise),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export default provider;
