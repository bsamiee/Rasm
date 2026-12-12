import { Array, Cause, Config, Effect, Formatter, Function, Layer, Logger, Metric, Option, Schema, Struct } from 'effect';
import { Otlp, OtlpSerialization } from 'effect/observability';
import { LogRecord } from '#/logs/record';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SERIALIZATIONS = { 'http/protobuf': OtlpSerialization.layerProtobuf, 'http/json': OtlpSerialization.layerJson };

// --- [COMPOSITION] ---------------------------------------------------------------------

const OtlpTelemetry = {
    layerFromConfig: ({ level, filter, sinks, runtimeMetrics, ...otlp }: Omit<NonNullable<Parameters<typeof Otlp.layerFromConfig>[0]>, 'loggerMergeWithExisting'> & Partial<Parameters<typeof LogRecord.layer>[1]> & { readonly runtimeMetrics?: boolean | undefined } = {}) =>
        Effect.gen(function* () {
            const protocol = yield* Config.Literals(Struct.keys(SERIALIZATIONS), 'OTEL_EXPORTER_OTLP_PROTOCOL').pipe(
                Config.withDefault('http/protobuf'),
                Effect.catch((error) => Effect.logWarning('OTEL_EXPORTER_OTLP_PROTOCOL unrecognized, using http/protobuf', Cause.fail(error)).pipe(Effect.as('http/protobuf' as const))),
            );
            const metrics =
                runtimeMetrics ??
                (yield* Effect.all([
                    Config.Boolean('OTEL_SDK_DISABLED').pipe(Config.withDefault(false)),
                    Config.Array(Schema.Trim, 'OTEL_METRICS_EXPORTER').pipe(Config.withDefault([])),
                    Config.URL('OTEL_EXPORTER_OTLP_METRICS_ENDPOINT').pipe(
                        Config.orElse(() => Config.URL('OTEL_EXPORTER_OTLP_ENDPOINT')),
                        Config.option,
                    ),
                ]).pipe(
                    Effect.map(([disabled, exporters, endpoint]) => !disabled && Array.contains(exporters, 'otlp') && Option.isSome(endpoint)),
                    Effect.orElseSucceed(Function.constFalse),
                ));
            return LogRecord.layer(Layer.mergeAll(Otlp.layerFromConfig({ ...otlp, loggerMergeWithExisting: true }), ...Array.liftPredicate(() => metrics)(Metric.enableRuntimeMetricsLayer)).pipe(Layer.provide(SERIALIZATIONS[protocol])), {
                level,
                filter,
                sinks: sinks ?? [LogRecord.make(otlp.resource).pipe(Logger.map(Formatter.formatJson), Logger.withLeveledConsole)],
            });
        }).pipe(Layer.unwrap),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { OtlpTelemetry };
