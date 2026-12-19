import { OtlpExport } from '@rasm/metrics/otlp';
import { Array, Cause, Config, Effect, Formatter, Layer, Logger, Option, type Record, Schema, SchemaTransformation, String } from 'effect';
import { OtlpLogger, OtlpSerialization, OtlpTracer } from 'effect/observability';
import { LogRecord } from '#/logs/record';

// --- [TYPES] ---------------------------------------------------------------------------

interface OtlpTelemetryOptions extends Partial<Parameters<typeof LogRecord.layer>[1]> {
    readonly resource?: NonNullable<Parameters<typeof OtlpLogger.layerFromConfig>[0]>['resource'];
    readonly headers?: NonNullable<Parameters<typeof OtlpLogger.layerFromConfig>[0]>['headers'];
    readonly concurrency?: NonNullable<Parameters<typeof OtlpLogger.layerFromConfig>[0]>['concurrency'];
    readonly onDrop?: NonNullable<Parameters<typeof OtlpLogger.layerFromConfig>[0]>['onDrop'];
    readonly tracerContext?: NonNullable<Parameters<typeof OtlpTracer.layerFromConfig>[0]>['context'];
    readonly loggerExcludeLogSpans?: boolean | undefined;
    readonly fiberMetrics?: boolean | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SERIALIZATIONS: Record.ReadonlyRecord<(typeof OtlpExport.Protocol)['Type'], Layer.Layer<OtlpSerialization.OtlpSerialization>> = { 'http/protobuf': OtlpSerialization.layerProtobuf, 'http/json': OtlpSerialization.layerJson };

// --- [MODELS] --------------------------------------------------------------------------

const LowerTrimmed = Schema.Trim.pipe(Schema.decode(SchemaTransformation.toLowerCase()));

// --- [COMPOSITION] ---------------------------------------------------------------------

const OtlpTelemetry = {
    layerFromConfig: ({ level, filter, sinks, fiberMetrics, ...otlp }: OtlpTelemetryOptions = {}) =>
        Effect.gen(function* () {
            const protocol = yield* Config.schema(OtlpExport.Protocol, 'OTEL_EXPORTER_OTLP_PROTOCOL').pipe(
                Config.withDefault('http/protobuf'),
                Effect.catch((error) => Effect.logWarning('OTEL_EXPORTER_OTLP_PROTOCOL unrecognized, using http/protobuf', Cause.fail(error)).pipe(Effect.as('http/protobuf' as const))),
            );
            return LogRecord.layer(
                Layer.mergeAll(
                    OtlpLogger.layerFromConfig({ resource: otlp.resource, headers: otlp.headers, concurrency: otlp.concurrency, onDrop: otlp.onDrop, excludeLogSpans: otlp.loggerExcludeLogSpans, mergeWithExisting: true }).pipe(Layer.provide(SERIALIZATIONS[protocol])),
                    OtlpTracer.layerFromConfig({ resource: otlp.resource, headers: otlp.headers, concurrency: otlp.concurrency, onDrop: otlp.onDrop, context: otlp.tracerContext }).pipe(Layer.provide(SERIALIZATIONS[protocol])),
                    OtlpExport.layer({ ...(otlp.resource !== undefined && { resource: otlp.resource }), ...(otlp.headers !== undefined && { headers: otlp.headers }), ...(fiberMetrics !== undefined && { fiberMetrics }) }),
                ),
                { level, filter, sinks: sinks ?? [LogRecord.make(otlp.resource).pipe(Logger.map(Formatter.formatJson), Logger.withLeveledConsole)] },
            );
        }).pipe(Layer.unwrap),
    exporters: Config.all({
        disabled: Config.Boolean('OTEL_SDK_DISABLED').pipe(Config.withDefault(false)),
        metricsEndpoint: Config.option(Config.URL('OTEL_EXPORTER_OTLP_METRICS_ENDPOINT')).pipe(Config.orElse(() => Config.succeed(Option.none()))),
        signals: Config.all({
            TRACES: Config.Array(LowerTrimmed, 'OTEL_TRACES_EXPORTER').pipe(Config.withDefault([])),
            METRICS: Config.option(Config.Array(LowerTrimmed, 'OTEL_METRICS_EXPORTER')),
            LOGS: Config.Array(LowerTrimmed, 'OTEL_LOGS_EXPORTER').pipe(Config.withDefault([])),
        }),
    }).pipe(
        Config.map(({ disabled, metricsEndpoint, signals }) => {
            const normalize = (names: readonly string[]) => (disabled || Array.contains(names, 'none') ? [] : Array.dedupe(names.filter(String.isNonEmpty)));
            return {
                TRACES: normalize(signals.TRACES),
                METRICS: normalize(Option.getOrElse(signals.METRICS, () => (Option.isSome(metricsEndpoint) ? ['otlp'] : []))),
                LOGS: normalize(signals.LOGS),
            };
        }),
    ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { OtlpTelemetry };
