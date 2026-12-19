import { Config, Effect, Formatter, Layer, Logger } from 'effect';
import { Otlp, OtlpSerialization } from 'effect/observability';
import { LogRecord } from '#/logs/record';

// --- [COMPOSITION] ---------------------------------------------------------------------

const serialization = Config.String('OTEL_EXPORTER_OTLP_PROTOCOL').pipe(
    Config.withDefault('http/protobuf'),
    Effect.map((protocol) => (protocol === 'http/json' ? OtlpSerialization.layerJson : OtlpSerialization.layerProtobuf)),
    Effect.orDie,
    Layer.unwrap,
);

const OtlpTelemetry = {
    serialization,
    layerFromConfig: ({ level, filter, sinks, ...options }: Partial<Parameters<typeof LogRecord.layer>[1]> & NonNullable<Parameters<typeof Otlp.layerFromConfig>[0]> = {}) =>
        LogRecord.layer(Otlp.layerFromConfig({ loggerMergeWithExisting: true, ...options }).pipe(Layer.provide(serialization)), { level, filter, sinks: sinks ?? [LogRecord.make(options.resource).pipe(Logger.map(Formatter.formatJson), Logger.withLeveledConsole)] }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { OtlpTelemetry };
