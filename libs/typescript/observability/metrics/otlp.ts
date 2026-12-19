import { ATTR_SERVICE_NAME, ATTR_SERVICE_VERSION } from '@opentelemetry/semantic-conventions';
import { ATTR_PROCESS_EXECUTABLE_NAME } from '@opentelemetry/semantic-conventions/incubating';
import { Array, Cause, Config, ConfigProvider, Duration, Effect, Exit, Function, Layer, Metric, Option, Predicate, Record, Schema, SchemaTransformation, Scope, String, Struct } from 'effect';
import { Headers, HttpClient, HttpClientRequest } from 'effect/http';
import { OtlpExporter, OtlpMetrics, type OtlpResource, OtlpSerialization } from 'effect/observability';
import { Meter } from '#/meter';

// --- [TYPES] ---------------------------------------------------------------------------

interface ResourceInput {
    readonly serviceName?: string | undefined;
    readonly serviceVersion?: string | undefined;
    readonly attributes?: Record.ReadonlyRecord<string, unknown> | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const STRIPPED_POINT_ATTRIBUTES: ReadonlySet<string> = new Set(['unit', 'time_unit']);
const SERIALIZATIONS = { 'http/protobuf': OtlpSerialization.layerProtobuf, 'http/json': OtlpSerialization.layerJson } as const;
const EMPTY_CONFIG_LAYER = ConfigProvider.layer(ConfigProvider.fromEnvRecord({}));

// --- [MODELS] --------------------------------------------------------------------------

const Token = Schema.Trim.pipe(Schema.decode(SchemaTransformation.toLowerCase()));
const PreferenceSchema = Schema.Literals(['cumulative', 'delta', 'lowmemory']);
const ProtocolSchema = Schema.Literals(Struct.keys(SERIALIZATIONS));
const PreferenceFromEnv = Token.pipe(Schema.decodeTo(PreferenceSchema));
const ProtocolFromEnv = Token.pipe(Schema.decodeTo(ProtocolSchema));
const CompressionFromEnv = Token.pipe(Schema.decodeTo(Schema.Literals(['gzip', 'none'])));
const PositiveMillisFromEnv = Schema.Trim.pipe(Schema.decodeTo(Schema.FiniteFromString), Schema.check(Schema.isInt(), Schema.isGreaterThan(0)));
const encodeUrl = Schema.encodeSync(Schema.URLFromString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readOptional = <A>(config: Config.Config<A>, variable: string): Effect.Effect<Option.Option<A>> => Config.option(config).pipe(Effect.catch((error) => Effect.logWarning(`${variable} unrecognized, ignoring`, Cause.fail(error)).pipe(Effect.as(Option.none<A>()))));

const decodePositiveDuration = (input: Duration.Input | undefined): Option.Option<Duration.Duration> => Option.fromUndefinedOr(input).pipe(Option.flatMap(Duration.fromInput), Option.filter(Duration.isPositive));

const decodeFiniteDuration = (input: Duration.Input | undefined): Option.Option<Duration.Duration> => decodePositiveDuration(input).pipe(Option.filter(Duration.isFinite));

const nonEmptyString = (value: unknown): string | undefined => (Predicate.isString(value) && String.hasNonWhitespace(value) ? value.trim() : undefined);

const normalizeResourceTier = (input: ResourceInput | undefined) => {
    const raw = input?.attributes ?? {};
    return {
        serviceName: nonEmptyString(input?.serviceName) ?? nonEmptyString(raw[ATTR_SERVICE_NAME]),
        serviceVersion: nonEmptyString(input?.serviceVersion) ?? nonEmptyString(raw[ATTR_SERVICE_VERSION]),
        attributes: Record.filter(raw, (_, key) => String.isNonEmpty(key) && key !== ATTR_SERVICE_NAME && key !== ATTR_SERVICE_VERSION),
    };
};

const stripPointAttributes = <Point extends { readonly attributes?: OtlpResource.KeyValue[] | undefined }>(point: Point) => (point.attributes === undefined ? point : { ...point, attributes: point.attributes.filter((attribute) => !STRIPPED_POINT_ATTRIBUTES.has(attribute.key)) });

const stripEmptyExtrema = <Point extends { readonly count?: number | undefined; readonly min?: number | undefined; readonly max?: number | undefined }>(point: Point) => ((point.count ?? 0) === 0 ? Struct.omit(point, ['min', 'max']) : point);

// --- [COMPOSITION] ---------------------------------------------------------------------

const OtlpExport = {
    Lifetime: Schema.Literals(['ephemeral', 'service']),
    Preference: PreferenceSchema,
    Protocol: ProtocolSchema,
    layer: (
        options: {
            readonly lifetime?: 'ephemeral' | 'service' | undefined;
            readonly preference?: typeof PreferenceSchema.Type | undefined;
            readonly temporality?: OtlpMetrics.AggregationTemporality | undefined;
            readonly defaults?: ResourceInput | undefined;
            readonly resource?: ResourceInput | undefined;
            readonly isolated?: boolean | undefined;
            readonly registry?: Metric.MetricRegistry | undefined;
            readonly fiberMetrics?: boolean | undefined;
            readonly url?: string | undefined;
            readonly headers?: Headers.Input | undefined;
            readonly compression?: NonNullable<Parameters<typeof OtlpMetrics.layer>[0]['compression']> | undefined;
            readonly protocol?: keyof typeof SERIALIZATIONS | undefined;
            readonly exportInterval?: Duration.Input | undefined;
            readonly shutdownTimeout?: Duration.Input | undefined;
            readonly requestTimeout?: Duration.Input | undefined;
        } = {},
    ): Layer.Layer<Meter | OtlpExporter.Flusher, never, HttpClient.HttpClient> =>
        Layer.unwrap(
            Effect.gen(function* () {
                const env = yield* Effect.all({
                    disabled: readOptional(Config.Boolean('OTEL_SDK_DISABLED'), 'OTEL_SDK_DISABLED'),
                    exporters: readOptional(Config.Array(Token, 'OTEL_METRICS_EXPORTER'), 'OTEL_METRICS_EXPORTER'),
                    metricsEndpoint: readOptional(Config.URL('OTEL_EXPORTER_OTLP_METRICS_ENDPOINT').pipe(Config.map(encodeUrl)), 'OTEL_EXPORTER_OTLP_METRICS_ENDPOINT'),
                    baseEndpoint: readOptional(Config.URL('OTEL_EXPORTER_OTLP_ENDPOINT').pipe(Config.map(Function.flow(HttpClientRequest.get, HttpClientRequest.appendUrl('/v1/metrics'), HttpClientRequest.toUrl, Option.map(encodeUrl)))), 'OTEL_EXPORTER_OTLP_ENDPOINT'),
                    preference: readOptional(Config.schema(PreferenceFromEnv, 'OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE'), 'OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE'),
                    metricsProtocol: readOptional(Config.schema(ProtocolFromEnv, 'OTEL_EXPORTER_OTLP_METRICS_PROTOCOL'), 'OTEL_EXPORTER_OTLP_METRICS_PROTOCOL'),
                    baseProtocol: readOptional(Config.schema(ProtocolFromEnv, 'OTEL_EXPORTER_OTLP_PROTOCOL'), 'OTEL_EXPORTER_OTLP_PROTOCOL'),
                    metricsCompression: readOptional(Config.schema(CompressionFromEnv, 'OTEL_EXPORTER_OTLP_METRICS_COMPRESSION'), 'OTEL_EXPORTER_OTLP_METRICS_COMPRESSION'),
                    baseCompression: readOptional(Config.schema(CompressionFromEnv, 'OTEL_EXPORTER_OTLP_COMPRESSION'), 'OTEL_EXPORTER_OTLP_COMPRESSION'),
                    metricsHeaders: readOptional(Config.Record(Schema.String, Schema.StringFromUriComponent, 'OTEL_EXPORTER_OTLP_METRICS_HEADERS', { trim: true }), 'OTEL_EXPORTER_OTLP_METRICS_HEADERS'),
                    baseHeaders: readOptional(Config.Record(Schema.String, Schema.StringFromUriComponent, 'OTEL_EXPORTER_OTLP_HEADERS', { trim: true }), 'OTEL_EXPORTER_OTLP_HEADERS'),
                    exportInterval: readOptional(Config.schema(PositiveMillisFromEnv, 'OTEL_METRIC_EXPORT_INTERVAL'), 'OTEL_METRIC_EXPORT_INTERVAL'),
                    metricsTimeout: readOptional(Config.schema(PositiveMillisFromEnv, 'OTEL_EXPORTER_OTLP_METRICS_TIMEOUT'), 'OTEL_EXPORTER_OTLP_METRICS_TIMEOUT'),
                    baseTimeout: readOptional(Config.schema(PositiveMillisFromEnv, 'OTEL_EXPORTER_OTLP_TIMEOUT'), 'OTEL_EXPORTER_OTLP_TIMEOUT'),
                    exportTimeout: readOptional(Config.schema(PositiveMillisFromEnv, 'OTEL_METRIC_EXPORT_TIMEOUT'), 'OTEL_METRIC_EXPORT_TIMEOUT'),
                    resourceAttributes: readOptional(Config.Record(Schema.StringFromUriComponent, Schema.StringFromUriComponent, 'OTEL_RESOURCE_ATTRIBUTES', { trim: true, keepEmptyValues: true }), 'OTEL_RESOURCE_ATTRIBUTES'),
                    serviceName: readOptional(Config.NonEmptyString('OTEL_SERVICE_NAME'), 'OTEL_SERVICE_NAME'),
                    serviceVersion: readOptional(Config.NonEmptyString('OTEL_SERVICE_VERSION'), 'OTEL_SERVICE_VERSION'),
                });
                const lifetime = options.lifetime ?? 'service';
                const temporality: OtlpMetrics.AggregationTemporality = options.temporality ?? ({ cumulative: 'cumulative', delta: 'delta', lowmemory: lifetime === 'ephemeral' ? 'delta' : 'cumulative' } as const)[options.preference ?? Option.getOrUndefined(env.preference) ?? 'lowmemory'];
                const isolated = options.isolated ?? lifetime === 'ephemeral';
                const registry: Metric.MetricRegistry = options.registry ?? (isolated ? new Map() : yield* Metric.MetricRegistry);
                const registryLayer = Layer.succeed(Metric.MetricRegistry, registry);
                const tierDefaults = normalizeResourceTier(options.defaults);
                const tierEnv = normalizeResourceTier({ serviceName: Option.getOrUndefined(env.serviceName), serviceVersion: Option.getOrUndefined(env.serviceVersion), attributes: Option.getOrUndefined(env.resourceAttributes) });
                const tierResource = normalizeResourceTier(options.resource);
                const attributes = { ...tierDefaults.attributes, ...tierEnv.attributes, ...tierResource.attributes };
                const executable = nonEmptyString(attributes[ATTR_PROCESS_EXECUTABLE_NAME]);
                const fallbackServiceName = executable !== undefined ? `unknown_service:${executable}` : 'unknown_service';
                const serviceName = tierResource.serviceName ?? tierEnv.serviceName ?? tierDefaults.serviceName ?? fallbackServiceName;
                const serviceVersion = tierResource.serviceVersion ?? tierEnv.serviceVersion ?? tierDefaults.serviceVersion;
                const resource = { serviceName, ...(serviceVersion !== undefined && { serviceVersion }), attributes };
                const disabled = Option.getOrElse(env.disabled, Function.constFalse);
                const exporters = Option.map(env.exporters, Array.filter(String.isNonEmpty));
                const explicitUrl = Option.fromUndefinedOr(options.url);
                const signalEndpoint = Option.orElse(explicitUrl, () => env.metricsEndpoint);
                const endpoint = Option.orElse(signalEndpoint, () => Option.flatten(env.baseEndpoint));
                const exportersAllowOtlp = Option.match(exporters, { onNone: () => Option.isSome(signalEndpoint), onSome: (names) => !Array.contains(names, 'none') && Array.contains(names, 'otlp') });
                const activeEndpoint = !disabled && exportersAllowOtlp ? endpoint : Option.none<string>();
                const envExportInterval = Option.map(env.exportInterval, Duration.millis);
                const envTimeout = Option.firstSomeOf([env.metricsTimeout, env.baseTimeout, env.exportTimeout]).pipe(Option.map(Duration.millis));
                const callerExportInterval = decodePositiveDuration(options.exportInterval);
                const callerShutdownTimeout = decodeFiniteDuration(options.shutdownTimeout);
                const callerRequestTimeout = decodeFiniteDuration(options.requestTimeout);
                const shutdownTimeout = Option.orElse(callerShutdownTimeout, () => envTimeout);
                const exportInterval = lifetime === 'ephemeral' ? Option.getOrElse(callerExportInterval, () => Duration.infinity) : Option.getOrUndefined(Option.orElse(callerExportInterval, () => envExportInterval));
                const requestTimeout = lifetime === 'ephemeral' ? Option.orElse(callerRequestTimeout, () => Option.flatMap(shutdownTimeout, (timeout) => Duration.divide(timeout, 2))) : Option.orElse(callerRequestTimeout, () => envTimeout);
                const envHeaders = Option.orElse(env.metricsHeaders, () => env.baseHeaders);
                const headers = Option.isNone(envHeaders) && options.headers === undefined ? undefined : Headers.merge(Headers.fromInput(Option.getOrUndefined(envHeaders)), Headers.fromInput(options.headers));
                const compression = options.compression ?? Option.getOrElse(Option.firstSomeOf([env.metricsCompression, env.baseCompression]), () => 'none' as const);
                const protocol = options.protocol ?? Option.getOrElse(Option.firstSomeOf([env.metricsProtocol, env.baseProtocol]), () => 'http/protobuf' as const);
                const enableFiberMetrics = options.fiberMetrics ?? (Option.isSome(activeEndpoint) && lifetime === 'service');
                const inactiveFiberLayer = options.fiberMetrics === false ? Metric.disableRuntimeMetricsLayer : Layer.empty;
                const fiberLayer = enableFiberMetrics ? Metric.enableRuntimeMetricsLayer : inactiveFiberLayer;
                return Option.match(activeEndpoint, {
                    onNone: () => Layer.mergeAll(Layer.effect(Meter, Meter.make({ registry, resource, temporality, lifetime, active: false, flush: Effect.void })), registryLayer, fiberLayer, OtlpExporter.layerFlusher),
                    onSome: (url) => {
                        const otlpOptions = { url, resource, ...(headers !== undefined && { headers }), compression, ...(exportInterval !== undefined && { exportInterval }), ...(Option.isSome(shutdownTimeout) && { shutdownTimeout: shutdownTimeout.value }), temporality };
                        const clientLayer = Layer.effect(HttpClient.HttpClient, HttpClient.HttpClient.useSync((client) => Option.match(requestTimeout, { onNone: () => client, onSome: (timeout) => HttpClient.timeout(client, timeout) })));
                        const exporterDeps = Layer.mergeAll(
                            registryLayer,
                            clientLayer,
                            Layer.effect(
                                OtlpSerialization.OtlpSerialization,
                                OtlpSerialization.OtlpSerialization.useSync((inner) => ({
                                    traces: inner.traces,
                                    logs: inner.logs,
                                    metrics: (data) =>
                                        inner.metrics({
                                            resourceMetrics: data.resourceMetrics.map((resourceMetric) => ({
                                                ...resourceMetric,
                                                scopeMetrics: resourceMetric.scopeMetrics.map((scopeMetric) => ({
                                                    ...scopeMetric,
                                                    metrics: scopeMetric.metrics.map((metric) => ({
                                                        ...metric,
                                                        ...(metric.gauge !== undefined && { gauge: { ...metric.gauge, dataPoints: metric.gauge.dataPoints.map(stripPointAttributes) } }),
                                                        ...(metric.sum !== undefined && { sum: { ...metric.sum, dataPoints: metric.sum.dataPoints.map(stripPointAttributes) } }),
                                                        ...(metric.histogram !== undefined && { histogram: { ...metric.histogram, dataPoints: metric.histogram.dataPoints.map((point) => stripPointAttributes(stripEmptyExtrema(point))) } }),
                                                        ...(metric.exponentialHistogram !== undefined && { exponentialHistogram: { ...metric.exponentialHistogram, dataPoints: metric.exponentialHistogram.dataPoints.map((point) => stripPointAttributes(stripEmptyExtrema(point))) } }),
                                                        ...(metric.summary !== undefined && { summary: { ...metric.summary, dataPoints: metric.summary.dataPoints.map(stripPointAttributes) } }),
                                                    })),
                                                })),
                                            })),
                                        }),
                                })),
                            ).pipe(Layer.provide(SERIALIZATIONS[protocol])),
                            EMPTY_CONFIG_LAYER,
                        );
                        return lifetime === 'ephemeral'
                            ? Layer.mergeAll(
                                  Layer.effect(
                                      Meter,
                                      Effect.gen(function* () {
                                          const parentScope = yield* Scope.Scope;
                                          const sharedFlusher = yield* OtlpExporter.Flusher;
                                          const exporterScope = yield* Scope.fork(parentScope);
                                          const drainOnce = yield* Effect.cached(Scope.close(exporterScope, Exit.void));
                                          yield* Scope.addFinalizer(parentScope, drainOnce);
                                          yield* OtlpMetrics.make(otlpOptions).pipe(Scope.provide(exporterScope), Effect.provideService(OtlpExporter.Flusher, { flush: sharedFlusher.flush, register: () => sharedFlusher.register(drainOnce) }));
                                          return yield* Meter.make({ registry, resource, temporality, lifetime, active: true, flush: drainOnce });
                                      }),
                                  ).pipe(Layer.provide(exporterDeps), Layer.provideMerge(OtlpExporter.layerFlusher)),
                                  registryLayer,
                                  fiberLayer,
                              )
                            : Layer.mergeAll(
                                  Layer.effect(
                                      Meter,
                                      OtlpExporter.Flusher.use((flusher) => Meter.make({ registry, resource, temporality, lifetime, active: true, flush: Option.match(shutdownTimeout, { onNone: () => flusher.flush, onSome: (timeout) => Effect.asVoid(Effect.timeoutOption(flusher.flush, timeout)) }) })),
                                  ).pipe(Layer.provideMerge(OtlpMetrics.layer(otlpOptions).pipe(Layer.provide(exporterDeps)))),
                                  registryLayer,
                                  fiberLayer,
                              );
                    },
                });
            }),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { OtlpExport };
