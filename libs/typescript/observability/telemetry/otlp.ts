import { Array, Cause, Config, Effect, Formatter, Function, Layer, Logger, Metric, Option, Record, Schema, Struct } from 'effect';
import { Otlp, OtlpSerialization } from 'effect/observability';
import { LogRecord } from '#/logs/record';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SERIALIZATIONS = { 'http/protobuf': OtlpSerialization.layerProtobuf, 'http/json': OtlpSerialization.layerJson };

// --- [MODELS] --------------------------------------------------------------------------

const Exporters = Config.all({
    disabled: Config.Boolean('OTEL_SDK_DISABLED').pipe(Config.withDefault(false)),
    signals: Config.all(Record.map({ TRACES: 'OTEL_TRACES_EXPORTER', METRICS: 'OTEL_METRICS_EXPORTER', LOGS: 'OTEL_LOGS_EXPORTER' }, (variable) => Config.Array(Schema.Trim, variable).pipe(Config.withDefault([])))),
}).pipe(Config.map(({ disabled, signals }) => Record.map(signals, (names) => (disabled || Array.contains(names, 'none') ? [] : Array.dedupe(names)))));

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
                    Exporters,
                    Config.URL('OTEL_EXPORTER_OTLP_METRICS_ENDPOINT').pipe(
                        Config.orElse(() => Config.URL('OTEL_EXPORTER_OTLP_ENDPOINT')),
                        Config.option,
                    ),
                ]).pipe(
                    Effect.map(([{ METRICS }, endpoint]) => Array.contains(METRICS, 'otlp') && Option.isSome(endpoint)),
                    Effect.orElseSucceed(Function.constFalse),
                ));
            return LogRecord.layer(Layer.mergeAll(Otlp.layerFromConfig({ ...otlp, loggerMergeWithExisting: true }), ...Array.liftPredicate(() => metrics)(Metric.enableRuntimeMetricsLayer)).pipe(Layer.provide(SERIALIZATIONS[protocol])), {
                level,
                filter,
                sinks: sinks ?? [LogRecord.make(otlp.resource).pipe(Logger.map(Formatter.formatJson), Logger.withLeveledConsole)],
            });
        }).pipe(Layer.unwrap),
    exporters: Exporters,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { OtlpTelemetry };
