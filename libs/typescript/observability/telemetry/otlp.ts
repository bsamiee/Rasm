import { Array, Config, Effect, Formatter, Function, Layer, Logger, type LogLevel, Metric, Option, Record, Schema, SchemaTransformation, type Scope, String, Struct } from 'effect';
import { Otlp, OtlpSerialization } from 'effect/observability';
import { LogFilter } from '#/log-filter';
import { LogRecord } from '#/log-record';

// --- [TYPES] ---------------------------------------------------------------------------

interface LocalOptions {
    readonly level?: LogLevel.LogLevel | undefined;
    readonly filter?: Record.ReadonlyRecord<string, LogLevel.LogLevel> | undefined;
    readonly sinks?: readonly (Logger.Logger<unknown, unknown> | Effect.Effect<Logger.Logger<unknown, unknown>, never, Scope.Scope>)[] | undefined;
    readonly runtimeMetrics?: boolean | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_PROTOCOL = 'http/protobuf';
const SERIALIZATIONS = {
    [DEFAULT_PROTOCOL]: OtlpSerialization.layerProtobuf,
    'http/json': OtlpSerialization.layerJson,
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Token = Schema.Trim.pipe(Schema.decode(SchemaTransformation.toLowerCase()));
const Protocol = Schema.Literals(Struct.keys(SERIALIZATIONS));

// --- [OPERATIONS] ----------------------------------------------------------------------

const readSignalEnabled = Effect.fnUntraced(function* (signal: 'LOGS' | 'METRICS' | 'TRACES') {
    const disabled = yield* Config.Boolean('OTEL_SDK_DISABLED').pipe(Effect.orElseSucceed(Function.constFalse));
    const exporters = yield* Config.Array(Token, `OTEL_${signal}_EXPORTER`).pipe(Effect.orElseSucceed(Array.empty<string>));
    return !disabled && Array.contains(exporters, 'otlp') && (yield* Effect.isSuccess(Config.URL('OTEL_EXPORTER_OTLP_ENDPOINT').pipe(Config.orElse(() => Config.URL(`OTEL_EXPORTER_OTLP_${signal}_ENDPOINT`)))));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const applyLocal = <A, E, R>(exporter: Layer.Layer<A, E, R>, { resource, level, filter, sinks, runtimeMetrics, protocol }: Omit<LocalOptions, 'runtimeMetrics'> & { readonly resource: Parameters<typeof LogRecord.make>[0]; readonly runtimeMetrics: boolean; readonly protocol: keyof typeof SERIALIZATIONS }) =>
    Layer.provideMerge(
        LogFilter.layer({ level, scopes: filter }),
        Layer.provideMerge(
            Layer.mergeAll(
                exporter,
                ...Metric.enableRuntimeMetricsLayer.pipe(
                    Option.liftPredicate(() => runtimeMetrics),
                    Option.toArray,
                ),
            ).pipe(Layer.provide(SERIALIZATIONS[protocol])),
            LogRecord.layer(sinks ?? [LogRecord.make(resource).pipe(Logger.map(Formatter.formatJson), Logger.withLeveledConsole)]),
        ),
    );

const layer = ({ level, filter, sinks, runtimeMetrics = true, protocol = DEFAULT_PROTOCOL, ...otlp }: Omit<Parameters<typeof Otlp.layer>[0], 'loggerMergeWithExisting'> & LocalOptions & { readonly protocol?: keyof typeof SERIALIZATIONS | undefined }) =>
    applyLocal(Otlp.layer({ ...otlp, loggerMergeWithExisting: true }), { resource: otlp.resource, level, filter, sinks, runtimeMetrics, protocol });

const layerFromConfig = ({ level, filter, sinks, runtimeMetrics, ...otlp }: Omit<NonNullable<Parameters<typeof Otlp.layerFromConfig>[0]>, 'loggerMergeWithExisting'> & LocalOptions = {}) =>
    Effect.gen(function* () {
        const signals = yield* Effect.all({ metrics: readSignalEnabled('METRICS'), logs: readSignalEnabled('LOGS'), traces: readSignalEnabled('TRACES') });
        const raw = yield* Config.schema(Token, 'OTEL_EXPORTER_OTLP_PROTOCOL').pipe(Effect.option, Effect.map(Option.filter((protocol) => String.isNonEmpty(protocol) && Record.some(signals, Function.identity))));
        const protocol = Option.filter(raw, Schema.is(Protocol));
        yield* Effect.logWarning(`OTEL_EXPORTER_OTLP_PROTOCOL unrecognized, using ${DEFAULT_PROTOCOL}`).pipe(Effect.annotateLogs({ protocol: Option.getOrUndefined(raw) }), Effect.when(Effect.succeed(Option.isSome(raw) && Option.isNone(protocol))));
        return applyLocal(Otlp.layerFromConfig({ ...otlp, loggerMergeWithExisting: true }), { resource: otlp.resource, level, filter, sinks, runtimeMetrics: runtimeMetrics ?? signals.metrics, protocol: Option.getOrElse(protocol, () => DEFAULT_PROTOCOL) });
    }).pipe(Layer.unwrap);

const OtlpTelemetry = { layer, layerFromConfig } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { OtlpTelemetry };
