import { Array, Config, Effect, Formatter, Function, Layer, Logger, type LogLevel, Metric, Option, type Record, Schema, SchemaTransformation, type Scope, Struct } from 'effect';
import { Otlp, OtlpSerialization, PrometheusMetrics } from 'effect/observability';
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
const NonEmptyToken = Token.check(Schema.isNonEmpty());
const Protocol = Schema.Literals(Struct.keys(SERIALIZATIONS));

// --- [OPERATIONS] ----------------------------------------------------------------------

const readSignalEnabled = Effect.fnUntraced(function* (signal: 'LOGS' | 'METRICS' | 'TRACES', hasBaseEndpoint: boolean) {
    const exporters = yield* Config.Array(Token, `OTEL_${signal}_EXPORTER`).pipe(Effect.orElseSucceed(Array.empty<string>));
    return Array.contains(exporters, 'otlp') ? hasBaseEndpoint || (yield* Effect.isSuccess(Config.URL(`OTEL_EXPORTER_OTLP_${signal}_ENDPOINT`))) : false;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const applyLocal = <A, E, R>(exporter: Layer.Layer<A, E, R>, resource: Parameters<typeof LogRecord.make>[0], { level, filter, sinks }: Pick<LocalOptions, 'level' | 'filter' | 'sinks'>) => {
    const sinkLayer = LogRecord.layer(sinks ?? [LogRecord.make(resource).pipe(Logger.map(Formatter.formatJson), Logger.withLeveledConsole)]);
    return Layer.provideMerge(LogFilter.layer({ level, scopes: filter }), Layer.provideMerge(exporter, sinkLayer));
};

const layer = (
    options: Omit<Parameters<typeof Otlp.layer>[0], 'loggerMergeWithExisting'> &
        LocalOptions & {
            readonly protocol?: keyof typeof SERIALIZATIONS | undefined;
        },
) => {
    const { level, filter, sinks, runtimeMetrics = true, protocol = DEFAULT_PROTOCOL, ...otlp } = options;
    const exporter = Layer.merge(Otlp.layer({ ...otlp, loggerMergeWithExisting: true }), runtimeMetrics ? Metric.enableRuntimeMetricsLayer : Layer.empty).pipe(Layer.provide(SERIALIZATIONS[protocol]));
    return applyLocal(exporter, otlp.resource, { level, filter, sinks });
};

const layerFromConfig = (options: Omit<NonNullable<Parameters<typeof Otlp.layerFromConfig>[0]>, 'loggerMergeWithExisting'> & LocalOptions = {}) => {
    const { level, filter, sinks, runtimeMetrics, ...otlp } = options;
    const exporter = Effect.gen(function* () {
        const disabled = yield* Config.Boolean('OTEL_SDK_DISABLED').pipe(Effect.orElseSucceed(Function.constFalse));
        const hasBaseEndpoint = !disabled && (yield* Effect.isSuccess(Config.URL('OTEL_EXPORTER_OTLP_ENDPOINT')));
        const [metrics, logs, traces] = disabled ? [false, false, false] : yield* Effect.all([readSignalEnabled('METRICS', hasBaseEndpoint), readSignalEnabled('LOGS', hasBaseEndpoint), readSignalEnabled('TRACES', hasBaseEndpoint)]);
        const raw = metrics || logs || traces ? yield* Config.schema(NonEmptyToken, 'OTEL_EXPORTER_OTLP_PROTOCOL').pipe(Effect.option) : Option.none();
        const serialization = raw.pipe(
            Option.filter(Schema.is(Protocol)),
            Option.map((protocol) => SERIALIZATIONS[protocol]),
        );
        yield* Effect.logWarning(`OTEL_EXPORTER_OTLP_PROTOCOL unrecognized, using ${DEFAULT_PROTOCOL}`).pipe(Effect.annotateLogs({ protocol: Option.getOrUndefined(raw) }), Effect.when(Effect.succeed(Option.isSome(raw) && Option.isNone(serialization))));
        const metricsEnabled = runtimeMetrics ?? metrics;
        return Layer.merge(Otlp.layerFromConfig({ ...otlp, loggerMergeWithExisting: true }), metricsEnabled ? Metric.enableRuntimeMetricsLayer : Layer.empty).pipe(Layer.provide(Option.getOrElse(serialization, () => SERIALIZATIONS[DEFAULT_PROTOCOL])));
    }).pipe(Layer.unwrap);
    return applyLocal(exporter, otlp.resource, { level, filter, sinks });
};

const OtlpTelemetry = {
    layer,
    layerFromConfig,
    prometheusHttp: PrometheusMetrics.layerHttp,
    formatPrometheus: PrometheusMetrics.format,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { OtlpTelemetry };
