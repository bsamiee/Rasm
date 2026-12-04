import { Array, Config, Effect, Formatter, Layer, Logger, Metric, Option, Record, References, Schema, SchemaTransformation, Struct } from 'effect';
import { Otlp, OtlpSerialization } from 'effect/observability';
import { Logging } from '#/logging';

// --- [TABLES] --------------------------------------------------------------------------

const SERIALIZATIONS = { 'http/protobuf': OtlpSerialization.layerProtobuf, 'http/json': OtlpSerialization.layerJson } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Token = Schema.Trim.pipe(Schema.decode(SchemaTransformation.toLowerCase()));
const config = Config.all({
    disabled: Config.Boolean('OTEL_SDK_DISABLED').pipe(Config.withDefault(false)),
    exporters: Config.Array(Token, 'OTEL_METRICS_EXPORTER').pipe(Config.withDefault([])),
    endpoint: Config.URL('OTEL_EXPORTER_OTLP_METRICS_ENDPOINT').pipe(
        Config.orElse(() => Config.URL('OTEL_EXPORTER_OTLP_ENDPOINT')),
        Config.option,
    ),
    protocol: Config.schema(Token.pipe(Schema.decodeTo(Schema.Literals(Struct.keys(SERIALIZATIONS)))), 'OTEL_EXPORTER_OTLP_PROTOCOL').pipe(Config.withDefault('http/protobuf')),
}).pipe(Config.map(({ disabled, exporters, endpoint, protocol }) => ({ runtimeMetrics: !disabled && Array.contains(exporters, 'otlp') && Option.isSome(endpoint), serialization: SERIALIZATIONS[protocol] })));

// --- [COMPOSITION] ---------------------------------------------------------------------

const layer = (
    options: Omit<NonNullable<Parameters<typeof Otlp.layerFromConfig>[0]>, 'loggerMergeWithExisting'> & {
        readonly level?: Parameters<typeof Logging.filter>[0] | undefined;
        readonly filter?: Parameters<typeof Logging.filter>[1] | undefined;
    } = {},
) => {
    const { level, filter, ...otlp } = options;
    const sink = Logging.layer([Logger.withLeveledConsole(Logger.map(Logging.record(otlp.resource), Formatter.formatJson))]);
    const exporter = Effect.map(config, ({ runtimeMetrics, serialization }) => Layer.provide(Layer.merge(Otlp.layerFromConfig({ ...otlp, loggerMergeWithExisting: true }), runtimeMetrics ? Metric.enableRuntimeMetricsLayer : Layer.empty), serialization)).pipe(Effect.orDie, Layer.unwrap);
    const telemetry = Layer.provideMerge(exporter, sink);
    return level === undefined && (filter === undefined || Record.isEmptyRecord(filter)) ? telemetry : Layer.provideMerge(Logging.filter(level ?? References.MinimumLogLevel.defaultValue(), filter ?? {}), telemetry);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { layer };
