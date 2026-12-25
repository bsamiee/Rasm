import { ATTR_ERROR_TYPE } from '@opentelemetry/semantic-conventions';
import { ATTR_OTEL_COMPONENT_TYPE, METRIC_OTEL_SDK_PROCESSOR_LOG_PROCESSED, METRIC_OTEL_SDK_PROCESSOR_SPAN_PROCESSED, OTEL_COMPONENT_TYPE_VALUE_BATCHING_LOG_PROCESSOR, OTEL_COMPONENT_TYPE_VALUE_BATCHING_SPAN_PROCESSOR } from '@opentelemetry/semantic-conventions/incubating';
import { Config, ConfigProvider, Duration, Effect, Formatter, Layer, Logger, LogLevel, Metric, Option, Predicate, Record, Schema, SchemaTransformation, String, UndefinedOr } from 'effect';
import { Headers } from 'effect/http';
import { type Otlp, OtlpExporter, OtlpLogger, OtlpMetrics, OtlpSerialization, OtlpTracer } from 'effect/observability';
import { LogRecord } from '#/logs/record';

// --- [VALUES] --------------------------------------------------------------------------

const LEVEL_ALIASES: Record.ReadonlyRecord<string, LogLevel.LogLevel> = { notice: 'Info', warning: 'Warn', critical: 'Fatal' };

const droppedItems = {
    logs: Metric.counter(METRIC_OTEL_SDK_PROCESSOR_LOG_PROCESSED, { incremental: true, attributes: { unit: '{log_record}', [ATTR_ERROR_TYPE]: 'queue_full', [ATTR_OTEL_COMPONENT_TYPE]: OTEL_COMPONENT_TYPE_VALUE_BATCHING_LOG_PROCESSOR } }),
    traces: Metric.counter(METRIC_OTEL_SDK_PROCESSOR_SPAN_PROCESSED, { incremental: true, attributes: { unit: '{span}', [ATTR_ERROR_TYPE]: 'queue_full', [ATTR_OTEL_COMPONENT_TYPE]: OTEL_COMPONENT_TYPE_VALUE_BATCHING_SPAN_PROCESSOR } }),
};

// --- [TYPES] ---------------------------------------------------------------------------

interface TelemetryOptions extends Partial<Parameters<typeof Otlp.layer>[0]>, NonNullable<Parameters<typeof LogRecord.layer>[1]> {
    readonly invalidSettings?: Parameters<typeof LogRecord.warnInvalidSettings>[0];
    readonly flushTimeout?: Duration.Input | undefined;
}

const Level = Schema.Trim.pipe(Schema.decode(SchemaTransformation.toLowerCase()), Schema.decode(SchemaTransformation.transform({ decode: (level): string => LEVEL_ALIASES[level] ?? String.capitalize(level), encode: String.toLowerCase })), Schema.decodeTo(Schema.Literals(LogLevel.values)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const millis = UndefinedOr.map((duration: Duration.Input) => `${Math.round(Duration.toMillis(duration))}`);
const amount = UndefinedOr.map((limit: number) => `${limit}`);

const beneathEnvironment = ({ baseUrl, headers, compression, metricsTemporality = 'delta', shutdownTimeout, loggerExportInterval, tracerExportInterval, metricsExportInterval, maxBatchSize, maxQueueSize, tracerSampler }: TelemetryOptions) =>
    ConfigProvider.layerAdd(
        ConfigProvider.fromEnvRecord(
            Record.filter(
                {
                    OTEL_LOGS_EXPORTER: 'otlp',
                    OTEL_METRICS_EXPORTER: 'otlp',
                    OTEL_TRACES_EXPORTER: 'otlp',
                    OTEL_EXPORTER_OTLP_ENDPOINT: baseUrl,
                    OTEL_EXPORTER_OTLP_HEADERS: UndefinedOr.map(headers, (input) =>
                        Object.entries<string>(Headers.fromInput(input))
                            .map(([name, value]) => `${name}=${encodeURIComponent(value)}`)
                            .join(','),
                    ),
                    OTEL_EXPORTER_OTLP_COMPRESSION: compression,
                    OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE: metricsTemporality,
                    OTEL_EXPORTER_OTLP_TIMEOUT: millis(shutdownTimeout),
                    OTEL_BLRP_SCHEDULE_DELAY: millis(loggerExportInterval),
                    OTEL_BLRP_MAX_EXPORT_BATCH_SIZE: amount(maxBatchSize),
                    OTEL_BLRP_MAX_QUEUE_SIZE: amount(maxQueueSize),
                    OTEL_BSP_SCHEDULE_DELAY: millis(tracerExportInterval),
                    OTEL_BSP_MAX_EXPORT_BATCH_SIZE: amount(maxBatchSize),
                    OTEL_BSP_MAX_QUEUE_SIZE: amount(maxQueueSize),
                    OTEL_METRIC_EXPORT_INTERVAL: millis(metricsExportInterval),
                    OTEL_TRACES_SAMPLER: UndefinedOr.map(tracerSampler, ({ parentBased = true }) => (parentBased ? 'parentbased_traceidratio' : 'traceidratio')),
                    OTEL_TRACES_SAMPLER_ARG: amount(tracerSampler?.ratio),
                },
                Predicate.isNotUndefined,
            ),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const serialization = Config.String('OTEL_EXPORTER_OTLP_PROTOCOL').pipe(
    Config.withDefault('http/protobuf'),
    Effect.map((protocol) => (protocol === 'http/json' ? OtlpSerialization.layerJson : OtlpSerialization.layerProtobuf)),
    Effect.orDie,
    Layer.unwrap,
);

const countDropped = (signal: keyof typeof droppedItems, onDrop?: (count: number) => void) =>
    Effect.map(Effect.context<never>(), (services) => (count: number) => {
        droppedItems[signal].updateUnsafe(count, services);
        onDrop?.(count);
    });

const layerFlusher = (timeout: Duration.Input = '3 seconds') =>
    OtlpExporter.Flusher.pipe(
        Effect.map((flusher) => ({ ...flusher, flush: Effect.asVoid(Effect.timeoutOption(flusher.flush, timeout)) })),
        Layer.effect(OtlpExporter.Flusher),
        Layer.provide(OtlpExporter.layerFlusher),
    );

const layer = (options: TelemetryOptions = {}) => {
    const { resource, concurrency, onDrop, level, filter, invalidSettings, loggers = [LogRecord.make(resource).pipe(Logger.map(Formatter.formatJson), Logger.withLeveledConsole)] } = options;
    const exporters = Effect.all({ logs: countDropped('logs', onDrop), traces: countDropped('traces', onDrop) }).pipe(
        Effect.map(({ logs, traces }) =>
            Layer.mergeAll(
                OtlpLogger.layerFromConfig({ resource, concurrency, onDrop: logs, excludeLogSpans: options.loggerExcludeLogSpans, mergeWithExisting: options.loggerMergeWithExisting }),
                OtlpMetrics.layerFromConfig({ resource }),
                OtlpTracer.layerFromConfig({ resource, concurrency, onDrop: traces, context: options.tracerContext }),
            ),
        ),
        Layer.unwrap,
        Layer.provide([serialization, beneathEnvironment(options)]),
    );
    return Layer.merge(layerFlusher(options.flushTimeout ?? options.shutdownTimeout), Layer.effectDiscard(LogRecord.warnInvalidSettings(invalidSettings))).pipe(Layer.provideMerge(LogRecord.layer(exporters, { level, filter, loggers })));
};

const Telemetry = {
    layer,
    layerConfig: (options: Config.Config<TelemetryOptions>) => options.pipe(Effect.map(layer), Layer.unwrap),
    layerFlusher,
    countDropped,
    environment: <Options extends Pick<TelemetryOptions, 'level' | 'filter' | 'invalidSettings'>>(options: Options) =>
        Config.all({ level: LogRecord.setting('level', (name) => Config.schema(Level, name)), filter: LogRecord.setting('filter', (name) => Config.Record(Schema.String, Level, name, { trim: true })) }).pipe(
            Config.map(({ level, filter }) => ({ ...options, level: level.value ?? options.level, filter: { ...options.filter, ...filter.value }, invalidSettings: [...level.invalidSettings, ...filter.invalidSettings] })),
        ),
    isExported: (signal: 'LOGS' | 'METRICS' | 'TRACES', options: TelemetryOptions = {}) =>
        Config.all({
            disabled: Config.withDefault(Config.Boolean('OTEL_SDK_DISABLED'), false),
            endpoint: Config.String(`OTEL_EXPORTER_OTLP_${signal}_ENDPOINT`).pipe(
                Config.orElse(() => Config.String('OTEL_EXPORTER_OTLP_ENDPOINT')),
                Config.option,
            ),
            exporters: Config.Array(Schema.String, `OTEL_${signal}_EXPORTER`),
        }).pipe(
            Effect.map(({ disabled, endpoint, exporters }) => !disabled && Option.exists(endpoint, String.isNonEmpty) && exporters.some((exporter) => exporter.trim().toLowerCase() === 'otlp')),
            Effect.orElseSucceed(() => false),
            Effect.provide(beneathEnvironment(options)),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Telemetry };
