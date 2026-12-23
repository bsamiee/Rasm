import { Config, ConfigProvider, Effect, Formatter, Layer, Logger, Struct } from 'effect';
import { Otlp, OtlpSerialization } from 'effect/observability';
import { LogRecord } from '#/logs/record';

// --- [COMPOSITION] ---------------------------------------------------------------------

const environment = Layer.merge(
    Config.String('OTEL_EXPORTER_OTLP_PROTOCOL').pipe(
        Config.withDefault('http/protobuf'),
        Effect.map((protocol) => (protocol === 'http/json' ? OtlpSerialization.layerJson : OtlpSerialization.layerProtobuf)),
        Effect.orDie,
        Layer.unwrap,
    ),
    ConfigProvider.layerAdd(ConfigProvider.fromEnvRecord(Struct.Record(['OTEL_LOGS_EXPORTER', 'OTEL_METRICS_EXPORTER', 'OTEL_TRACES_EXPORTER'], 'otlp'))),
);

const OtlpTelemetry = {
    environment,
    layerFromConfig: ({ level, filter, sinks, ...options }: Partial<Parameters<typeof LogRecord.layer>[1]> & NonNullable<Parameters<typeof Otlp.layerFromConfig>[0]> = {}) =>
        LogRecord.layer(Otlp.layerFromConfig({ loggerMergeWithExisting: true, ...options }).pipe(Layer.provide(environment)), { level, filter, sinks: sinks ?? [LogRecord.make(options.resource).pipe(Logger.map(Formatter.formatJson), Logger.withLeveledConsole)] }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { OtlpTelemetry };
