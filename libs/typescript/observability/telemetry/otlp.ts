import { Array, Config, Effect, Function, Layer, Logger, type LogLevel, Metric, Option, Record, References, Schema, SchemaTransformation, type Scope, Struct } from 'effect';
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

// --- [TABLES] --------------------------------------------------------------------------

const SERIALIZATIONS = {
    [DEFAULT_PROTOCOL]: OtlpSerialization.layerProtobuf,
    'http/json': OtlpSerialization.layerJson,
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Token = Schema.Trim.pipe(Schema.decode(SchemaTransformation.toLowerCase()));
const Protocol = Schema.Literals(Struct.keys(SERIALIZATIONS));

// --- [OPERATIONS] ----------------------------------------------------------------------

const readProtocol = Effect.fnUntraced(function* () {
    const raw = yield* Config.schema(Token, 'OTEL_EXPORTER_OTLP_PROTOCOL').pipe(Effect.option);
    if (Option.isNone(raw) || raw.value === '') {
        return DEFAULT_PROTOCOL;
    }
    if (Schema.is(Protocol)(raw.value)) {
        return raw.value;
    }
    yield* Effect.logWarning(`OTEL_EXPORTER_OTLP_PROTOCOL unrecognized, using ${DEFAULT_PROTOCOL}`).pipe(Effect.annotateLogs({ protocol: raw.value }));
    return DEFAULT_PROTOCOL;
});

const readSignalEnabled = Effect.fnUntraced(function* (signal: 'LOGS' | 'METRICS' | 'TRACES') {
    const exporters = yield* Config.Array(Token, `OTEL_${signal}_EXPORTER`).pipe(Effect.orElseSucceed(Array.empty<string>));
    if (!Array.contains(exporters, 'otlp')) {
        return false;
    }
    return yield* Config.URL(`OTEL_EXPORTER_OTLP_${signal}_ENDPOINT`).pipe(
        Config.orElse(() => Config.URL('OTEL_EXPORTER_OTLP_ENDPOINT')),
        Effect.isSuccess,
    );
});

const applyLocal = <A, E, R>(exporter: Layer.Layer<A, E, R>, resource: Parameters<typeof LogRecord.json>[0], { level, filter, sinks }: Pick<LocalOptions, 'level' | 'filter' | 'sinks'>) => {
    const sinkLayer = LogRecord.layer(sinks ?? [Logger.withLeveledConsole(LogRecord.json(resource))]);
    const telemetry = Layer.provideMerge(exporter, sinkLayer);
    return level === undefined && (filter === undefined || Record.isEmptyRecord(filter)) ? telemetry : Layer.provideMerge(LogFilter.layer(level ?? References.MinimumLogLevel.defaultValue(), filter ?? {}), telemetry);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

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
        const [metrics, logs, traces] = disabled ? [false, false, false] : yield* Effect.all([readSignalEnabled('METRICS'), readSignalEnabled('LOGS'), readSignalEnabled('TRACES')]);
        const protocol = metrics || logs || traces ? yield* readProtocol() : DEFAULT_PROTOCOL;
        const metricsEnabled = runtimeMetrics ?? metrics;
        return Layer.merge(Otlp.layerFromConfig({ ...otlp, loggerMergeWithExisting: true }), metricsEnabled ? Metric.enableRuntimeMetricsLayer : Layer.empty).pipe(Layer.provide(SERIALIZATIONS[protocol]));
    }).pipe(Layer.unwrap);
    return applyLocal(exporter, otlp.resource, { level, filter, sinks });
};

const OtlpTelemetry = { layer, layerFromConfig } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { OtlpTelemetry };
