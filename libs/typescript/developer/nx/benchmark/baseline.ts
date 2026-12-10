import { basename, dirname, join } from 'node:path';
import { arch, platform } from 'node:process';
import { Effect, FileSystem, Formatter, Option, Schema } from 'effect';
import { NxError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_BASELINES_DIR = 'tests/benchmarks/baselines';

// --- [MODELS] --------------------------------------------------------------------------

const Direction = Schema.Literals(['lower', 'higher']);

class MetricSeries extends Schema.Opaque<MetricSeries>()(
    Schema.Struct({
        samples: Schema.NonEmptyArray(Schema.Finite),
        unit: Schema.optionalKey(Schema.NonEmptyString),
        direction: Schema.optionalKey(Direction),
        zeroTolerance: Schema.optionalKey(Schema.Boolean),
    }),
) {}

class BenchmarkRecord extends Schema.Opaque<BenchmarkRecord>()(
    Schema.Struct({
        name: Schema.NonEmptyString,
        metrics: Schema.Record(Schema.String, MetricSeries),
        error: Schema.optionalKey(Schema.String),
        skipped: Schema.optionalKey(Schema.Boolean),
        skipReason: Schema.optionalKey(Schema.String),
        digest: Schema.optionalKey(Schema.String),
    }),
) {}

class HostMetadata extends Schema.Opaque<HostMetadata>()(
    Schema.Struct({
        platform: Schema.NonEmptyString,
        arch: Schema.NonEmptyString,
        gpu: Schema.optionalKey(Schema.NonEmptyString),
        cpuModel: Schema.optionalKey(Schema.String),
        cpuCores: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
        commit: Schema.optionalKey(Schema.String),
        capturedAt: Schema.optionalKey(Schema.String),
    }),
) {}

class Suite extends Schema.Opaque<Suite>()(
    Schema.Struct({
        schemaVersion: Schema.Literal(1).pipe(Schema.withDecodingDefaultKey(Effect.succeed(1))),
        ecosystem: Schema.NonEmptyString,
        suite: Schema.NonEmptyString,
        host: Schema.optionalKey(HostMetadata),
        benchmarks: Schema.Array(BenchmarkRecord),
    }),
) {}

const SuiteJson = Schema.fromJsonString(Suite);

// --- [OPERATIONS] ----------------------------------------------------------------------

const hostKey = (options: { readonly platform?: string; readonly arch?: string; readonly gpu?: string } = {}): string => {
    const resolvedPlatform = options.platform ?? platform;
    const resolvedArch = options.arch ?? arch;
    return options.gpu === undefined ? `${resolvedPlatform}-${resolvedArch}` : `${resolvedPlatform}-${resolvedArch}-${options.gpu}`;
};

const resolvePath = (options: {
    readonly root: string;
    readonly baselinesDir?: string;
    readonly ecosystem?: string;
    readonly suite: string;
    readonly platform?: string;
    readonly arch?: string;
    readonly gpu?: string;
}): string =>
    join(
        options.root,
        options.baselinesDir ?? DEFAULT_BASELINES_DIR,
        ...(options.ecosystem === undefined ? [] : [options.ecosystem]),
        hostKey({
            ...(options.platform !== undefined && { platform: options.platform }),
            ...(options.arch !== undefined && { arch: options.arch }),
            ...(options.gpu !== undefined && { gpu: options.gpu }),
        }),
        `${options.suite}.json`,
    );

const decode = (text: string, subject: string) => Schema.decodeEffect(SuiteJson)(text).pipe(Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [subject] }, subject)));

const encode = (suite: Suite): string => `${Formatter.formatJson(Schema.encodeSync(Suite)(suite), { space: 4 })}\n`;

const read = Effect.fnUntraced(function* (filePath: string) {
    const fs = yield* FileSystem.FileSystem;
    const text = yield* fs.readFileString(filePath).pipe(
        Effect.asSome,
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
    );
    return yield* Option.map(text, (content) => decode(content, filePath)).pipe(Effect.transposeOption);
});

const writeAtomic = Effect.fnUntraced(function* (filePath: string, suite: Suite) {
    const fs = yield* FileSystem.FileSystem;
    const folder = dirname(filePath);
    yield* fs.makeDirectory(folder, { recursive: true });
    const stagingDir = yield* fs.makeTempDirectoryScoped({ directory: folder, prefix: `.${basename(filePath)}-` });
    const staged = join(stagingDir, basename(filePath));
    yield* fs.writeFileString(staged, encode(suite));
    yield* fs.rename(staged, filePath);
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Baseline = {
    DEFAULT_BASELINES_DIR,
    Direction,
    MetricSeries,
    BenchmarkRecord,
    HostMetadata,
    Suite,
    SuiteJson,
    hostKey,
    resolvePath,
    decode,
    encode,
    read,
    writeAtomic,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Baseline };
