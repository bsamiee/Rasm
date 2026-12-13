import { platform } from 'node:process';
import { layer } from '@effect/platform-node/NodeFileSystem';
import { Effect, FileSystem, Formatter, Option, Schema } from 'effect';
import type { BenchmarkProvider } from 'vitest';
import { Counters } from '#/bench/counters';
import { BenchEnvironment } from '#/bench/environment';
import { HeapProfiler } from '#/bench/heap';
import { Sampler } from '#/bench/sampler';

// --- [CONSTANTS] -----------------------------------------------------------------------

const COUNTED = platform === 'darwin';

// --- [MODELS] --------------------------------------------------------------------------

const Batches = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Int.check(Schema.isGreaterThan(0))));

// --- [OPERATIONS] ----------------------------------------------------------------------

const probe =
    (subject: Parameters<Parameters<typeof Sampler.measure>[1]['probe']>[0]) =>
    <A, E, R>(timing: Effect.Effect<A, E, R>) =>
        Effect.zipWith(COUNTED ? Counters.probe(subject)(timing) : Sampler.bare()(timing), HeapProfiler.measure(subject), ([value, counted], metrics) => [value, { host: counted.host, metrics: { ...counted.metrics, ...metrics } }] as const);

const batchFile = Option.fromUndefinedOr(BenchEnvironment.batches());

const readBatches = FileSystem.FileSystem.use((fs) =>
    Option.match(batchFile, {
        onNone: () => Effect.succeed({}),
        onSome: (file) => fs.readFileString(file).pipe(Effect.flatMap(Schema.decodeEffect(Batches)), Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed({}))),
    }),
);

const writeBatches = (batches: Record<string, number>) => FileSystem.FileSystem.use((fs) => Option.match(batchFile, { onNone: () => Effect.void, onSome: (file) => fs.writeFileString(file, Formatter.formatJson(batches)) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const provider: BenchmarkProvider = {
    run: (group) =>
        Effect.gen(function* () {
            const smoke = BenchEnvironment.isSmoke();
            const held = yield* readBatches;
            const measured = yield* Sampler.measure(group, { smoke, batches: held, probe: smoke ? Sampler.bare : probe });
            yield* smoke ? Effect.void : writeBatches({ ...held, ...measured.batches });
            yield* Sampler.record(group, { ...measured, host: BenchEnvironment.host() });
            return measured.results;
        }).pipe(Effect.provide(layer), Effect.runPromise),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export default provider;
