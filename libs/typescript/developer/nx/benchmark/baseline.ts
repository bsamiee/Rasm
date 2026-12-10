import { basename, dirname, join } from 'node:path';
import { arch, platform } from 'node:process';
import { Effect, FileSystem, Formatter, Option, Record, Schema, String } from 'effect';
import { Sample } from '#/benchmark/sample';
import { NxError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TIME_UNIT_NS: Record.ReadonlyRecord<string, number> = { ns: 1, us: 1e3, µs: 1e3, ms: 1e6, s: 1e9 };

// --- [MODELS] --------------------------------------------------------------------------

const MetricPolarity = Schema.Literals(['lower', 'higher']);
const BudgetKind = Schema.Literals(['latency', 'zero-tolerance', 'ceiling', 'instructions']);

class MetricSeries extends Schema.Class<MetricSeries, { readonly brand: unique symbol }>('MetricSeries')({
    samples: Schema.NonEmptyArray(Schema.Finite),
    unit: Schema.optionalKey(Schema.NonEmptyString),
    polarity: MetricPolarity.pipe(Schema.withDecodingDefaultKey(Effect.succeed('lower')), Schema.withConstructorDefault(Effect.succeed('lower' as const))),
    budget: BudgetKind.pipe(Schema.withDecodingDefaultKey(Effect.succeed('latency')), Schema.withConstructorDefault(Effect.succeed('latency' as const))),
}) {
    get timeScaleNs(): Option.Option<number> {
        return Option.fromUndefinedOr(this.unit).pipe(Option.flatMap((unit) => Record.get(TIME_UNIT_NS, unit)));
    }

    toSample(scale = 1): Sample {
        return Sample.of(scale === 1 ? this.samples : this.samples.map((value) => value * scale));
    }

    pairedWith(candidate: MetricSeries) {
        return this.timeScaleNs.pipe(
            Option.orElse(() => candidate.timeScaleNs),
            Option.match({
                onNone: () => ({ isTimed: false, unit: this.unit ?? candidate.unit, baseSample: this.toSample(), candSample: candidate.toSample() }),
                onSome: (scale) => ({ isTimed: true, unit: 'ns', baseSample: this.toSample(scale), candSample: candidate.toSample(Option.getOrElse(candidate.timeScaleNs, () => scale)) }),
            }),
        );
    }
}

class BenchmarkRecord extends Schema.Class<BenchmarkRecord, { readonly brand: unique symbol }>('BenchmarkRecord')({
    name: Schema.NonEmptyString,
    metrics: Schema.Record(Schema.String, MetricSeries),
    error: Schema.optionalKey(Schema.String),
    skipped: Schema.optionalKey(Schema.Boolean),
    skipReason: Schema.optionalKey(Schema.String),
    digest: Schema.optionalKey(Schema.String),
}) {
    get isErrored(): boolean {
        return this.error !== undefined || this.skipped === true || this.skipReason !== undefined;
    }

    get failureMessage(): string {
        return this.error ?? this.skipReason ?? 'benchmark reported error or skip';
    }
}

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

class Suite extends Schema.Class<Suite, { readonly brand: unique symbol }>('Suite')({
    schemaVersion: Schema.Literal(1).pipe(Schema.withDecodingDefaultKey(Effect.succeed(1)), Schema.withConstructorDefault(Effect.succeed(1 as const))),
    ecosystem: Schema.NonEmptyString,
    suite: Schema.NonEmptyString,
    host: Schema.optionalKey(HostMetadata),
    benchmarks: Schema.Array(BenchmarkRecord),
}) {
    // --- [PATHS]

    static readonly hostKey = (options: { readonly platform?: string; readonly arch?: string; readonly gpu?: string } = {}): string => [options.platform ?? platform, options.arch ?? arch, ...Option.toArray(Option.fromUndefinedOr(options.gpu).pipe(Option.filter(String.isNonEmpty)))].join('-');

    static readonly resolvePath = (options: { readonly root: string; readonly baselinesDir?: string; readonly ecosystem?: string; readonly suite: string; readonly platform?: string; readonly arch?: string; readonly gpu?: string }): string =>
        join(
            options.root,
            options.baselinesDir ?? 'tests/benchmarks/baselines',
            ...Option.toArray(Option.fromUndefinedOr(options.ecosystem).pipe(Option.filter(String.isNonEmpty))),
            Suite.hostKey({
                ...(options.platform !== undefined && { platform: options.platform }),
                ...(options.arch !== undefined && { arch: options.arch }),
                ...(options.gpu !== undefined && { gpu: options.gpu }),
            }),
            `${options.suite}.json`,
        );

    // --- [CODECS]

    static readonly decode = (text: string, subject: string): Effect.Effect<Suite, NxError> => Schema.decodeEffect(SuiteJson)(text).pipe(Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [subject] }, subject)));

    static readonly read = Effect.fnUntraced(function* (filePath: string) {
        const fs = yield* FileSystem.FileSystem;
        const text = yield* fs.readFileString(filePath).pipe(
            Effect.asSome,
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        );
        return yield* Option.map(text, (content) => Suite.decode(content, filePath)).pipe(Effect.transposeOption);
    });

    // --- [OPERATIONS]

    erroredEntries() {
        return this.benchmarks.filter((entry) => entry.isErrored).map((entry) => ({ benchmark: entry.name, message: entry.failureMessage }));
    }

    encode(): string {
        return `${Formatter.formatJson(Schema.encodeSync(Suite)(this), { space: 4 })}\n`;
    }

    writeAtomic(filePath: string) {
        return Effect.gen({ self: this }, function* () {
            const fs = yield* FileSystem.FileSystem;
            const folder = dirname(filePath);
            yield* fs.makeDirectory(folder, { recursive: true });
            const staged = join(yield* fs.makeTempDirectoryScoped({ directory: folder, prefix: `.${basename(filePath)}-` }), basename(filePath));
            yield* fs.writeFileString(staged, this.encode());
            yield* fs.rename(staged, filePath);
        }).pipe(Effect.scoped);
    }
}

const SuiteJson = Schema.fromJsonString(Suite);

// --- [EXPORTS] -------------------------------------------------------------------------

export { BenchmarkRecord, HostMetadata, MetricSeries, Suite };
