import { dirname, join, parse } from 'node:path';
import process, { type ProcessEventMap } from 'node:process';
import type { TemporalityPreference } from '@effect/opentelemetry/OtelMetrics';
import { layerGlobal, makeExternalSpan } from '@effect/opentelemetry/OtelTracer';
import { configToAttributes, layerEmpty } from '@effect/opentelemetry/Resource';
import { context, type DiagLogger, DiagLogLevel, diag, logs, metrics, propagation, ROOT_CONTEXT, type TracerProvider, trace } from '@opentelemetry/api';
import { diagLogLevelFromString, getStringFromEnv, W3CTraceContextPropagator } from '@opentelemetry/core';
import { EnvironmentGetter } from '@opentelemetry/propagator-env-carrier';
import type { IMetricReader, MetricProducer, PushMetricExporter } from '@opentelemetry/sdk-metrics';
import type { StartSdkFromConfigOptions, StartSdkFromEnvOptions } from '@opentelemetry/sdk-node';
import { ATTR_SERVICE_NAME, ATTR_SERVICE_VERSION } from '@opentelemetry/semantic-conventions';
import { ATTR_PROCESS_PID } from '@opentelemetry/semantic-conventions/incubating';
import { Array, Cause, Config, Context, Duration, Effect, Equal, Exit, Formatter, Function, Layer, Logger, LogLevel, Option, Predicate, Record, References, Result, Runtime, Schema, SchemaGetter, SchemaTransformation, type Scope, String, Struct } from 'effect';
import { HttpTraceContext } from 'effect/http';
import envPaths from 'env-paths';
import { LogFilter } from '#/log-filter';
import { LogRecord } from '#/log-record';
import { NodeMetrics } from '#/node-metrics';
import { RotatingFile } from '#/rotating-file';
import { SystemLog } from '#/system-log';

// --- [TYPES] ---------------------------------------------------------------------------

type DeclarativeConfig = Parameters<NonNullable<StartSdkFromConfigOptions['customizeConfig']>>[0];

type Sink = Logger.Logger<unknown, unknown> | Effect.Effect<Logger.Logger<unknown, unknown>, never, Scope.Scope>;

interface NodeOptions {
    readonly resource: Parameters<typeof configToAttributes>[0];
    readonly level?: LogLevel.LogLevel | undefined;
    readonly filter?: Record.ReadonlyRecord<string, LogLevel.LogLevel> | undefined;
    readonly file?: { readonly path: string; readonly rotation?: RotatingFile | undefined } | undefined;
    readonly sinks?: readonly Sink[] | undefined;
    readonly metrics?: false | Parameters<typeof NodeMetrics.layer>[0] | undefined;
    readonly sdk?: StartSdkFromEnvOptions | undefined;
    readonly shutdownTimeout?: Duration.Input | undefined;
}

interface NodeConfigOptions extends Omit<NodeOptions, 'file'> {
    readonly target: 'file' | 'stderr';
    readonly file?: string | undefined;
    readonly rotation?: RotatingFile | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_SHUTDOWN_TIMEOUT = Duration.seconds(3);
const DIAG_DEDUPE_LIMIT = 256;
const OTEL_GLOBAL_API_KEY = Symbol.for('opentelemetry.js.api.1');
const OTEL_GLOBAL_CONFIG_KEY = Symbol.for('io.opentelemetry.js.api.config');
const SUPPORTED_SIGNAL_EXPORTERS = {
    traces: new Set(['otlp', 'console']),
    metrics: new Set(['otlp', 'console', 'prometheus']),
    logs: new Set(['otlp', 'console']),
};
const DIAG_LEVELS: Record<keyof DiagLogger, LogLevel.Severity> = {
    error: 'Error',
    warn: 'Warn',
    info: 'Info',
    debug: 'Debug',
    verbose: 'Trace',
};
const CONFIG_DIAG_LEVELS: Record.ReadonlyRecord<string, DiagLogLevel> = {
    trace: DiagLogLevel.VERBOSE,
    debug: DiagLogLevel.DEBUG,
    info: DiagLogLevel.INFO,
    warn: DiagLogLevel.WARN,
    error: DiagLogLevel.ERROR,
    fatal: DiagLogLevel.NONE,
};

// --- [TABLES] --------------------------------------------------------------------------

const METRIC_EXPORTERS = {
    grpc: () => import('@opentelemetry/exporter-metrics-otlp-grpc').then(({ OTLPMetricExporter }) => new OTLPMetricExporter()),
    'http/json': () => import('@opentelemetry/exporter-metrics-otlp-http').then(({ OTLPMetricExporter }) => new OTLPMetricExporter()),
    'http/protobuf': () => import('@opentelemetry/exporter-metrics-otlp-proto').then(({ OTLPMetricExporter }) => new OTLPMetricExporter()),
} satisfies Record<string, () => Promise<PushMetricExporter>>;

// --- [MODELS] --------------------------------------------------------------------------

const Token = Schema.Trim.pipe(Schema.decode(SchemaTransformation.toLowerCase()));
const NonEmptyToken = Token.check(Schema.isNonEmpty());
const PositiveInt = Schema.Trim.pipe(Schema.decodeTo(Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(0))));
const Port = PositiveInt.check(Schema.isLessThanOrEqualTo(65_535));
const Target = Token.pipe(Schema.decodeTo(Schema.Literals(['file', 'stderr'])));
const MetricProtocol = Schema.Literals(Struct.keys(METRIC_EXPORTERS));
const FilterConfig = Schema.Union([
    LogFilter.Scopes,
    Schema.Array(LogFilter.Scope).pipe(
        Schema.decodeTo(Schema.Record(Schema.String, Schema.Literals(LogLevel.values)), {
            decode: SchemaGetter.transform(Record.fromEntries),
            encode: SchemaGetter.transform(Record.toEntries),
        }),
    ),
    Schema.Record(Schema.Trim.check(Schema.isNonEmpty(), Schema.isPattern(/^[^=,]+$/u)), LogFilter.Level),
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readDiagLevel = Config.schema(NonEmptyToken, 'OTEL_LOG_LEVEL').pipe(Effect.map(diagLogLevelFromString), Effect.filterOrFail(Predicate.isNotUndefined), Effect.orElseSucceed(Function.constant(DiagLogLevel.WARN)));

const readMetricTemporality = Config.schema(NonEmptyToken, 'OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE').pipe(
    Effect.map((value): TemporalityPreference => (value === 'delta' || value === 'lowmemory' ? 'delta' : 'cumulative')),
    Effect.orElseSucceed(Function.constant<TemporalityPreference>('cumulative')),
);

const readPrometheusHost = Config.schema(Schema.Trim.check(Schema.isNonEmpty()), 'OTEL_EXPORTER_PROMETHEUS_HOST').pipe(Effect.option);

const readPrometheusPort = Config.option(Config.schema(Port, 'OTEL_EXPORTER_PROMETHEUS_PORT')).pipe(
    Effect.tapError((error) => Effect.logWarning('OTEL_EXPORTER_PROMETHEUS_PORT invalid, using default', Cause.fail(error))),
    Effect.orElseSucceed(Option.none<number>),
);

const isInterrupted = <A, E>(exit: Exit.Exit<A, E>) => Exit.isFailure(exit) && Cause.hasInterruptsOnly(exit.cause);

const hasDelegate = (provider: TracerProvider): provider is TracerProvider & { readonly getDelegate: () => TracerProvider } => Predicate.hasProperty(provider, 'getDelegate') && Predicate.isFunction(provider.getDelegate);

const unwrapTracerProvider = (provider: TracerProvider) => (hasDelegate(provider) ? provider.getDelegate() : provider);

const readPositiveInt = (variable: string, fallback: number) => Config.schema(PositiveInt, variable).pipe(Effect.orElseSucceed(Function.constant(fallback)));

const readLogSetting = <A>(setting: string, config: Config.Config<A>) => config.pipe(Config.option, Config.nested(setting), Config.nested('log'));

const readOption = <A>(result: Result.Result<Option.Option<A>, Config.ConfigError>): Option.Option<A> => Result.getOrElse(result, Option.none);

const readProperty = (target: object, key: PropertyKey): unknown => Object.getOwnPropertyDescriptor(target, key)?.value;

const readOtelGlobal = (key: string): unknown => {
    const api = readProperty(globalThis, OTEL_GLOBAL_API_KEY);
    return Predicate.isObject(api) ? readProperty(api, key) : undefined;
};

const restoreDiag = (previous: unknown) => {
    if (previous === undefined) {
        diag.disable();
        return;
    }
    const api = readProperty(globalThis, OTEL_GLOBAL_API_KEY);
    if (Predicate.isObject(api)) {
        Reflect.set(api, 'diag', previous);
    }
};

const diagLevelFromConfig = (level: DeclarativeConfig['log_level'], fallback: DiagLogLevel): DiagLogLevel => {
    if (Predicate.isNullish(level)) {
        return fallback;
    }
    if (level === 'trace') {
        return DiagLogLevel.ALL;
    }
    return CONFIG_DIAG_LEVELS[level.replace(/[2-4]$/u, '')] ?? fallback;
};

const createDiagLogger = (local: Effect.Success<ReturnType<typeof Effect.context<never>>>): DiagLogger => {
    const seen = new Set<string>();
    const run = Effect.runSyncWith(Context.add(local, References.MinimumLogLevel, 'Trace'));
    return Record.map(DIAG_LEVELS, (severity) => (message: string, ...args: unknown[]) => {
        const key = `${severity}:${Predicate.isString(message) ? message : Formatter.format(message)}`;
        if (seen.has(key)) {
            return;
        }
        const oldest = seen.size >= DIAG_DEDUPE_LIMIT ? seen.values().next().value : undefined;
        if (oldest !== undefined) {
            seen.delete(oldest);
        }
        seen.add(key);
        run(Effect.logWithLevel(severity)(message, ...args));
    });
};

const snapshotGlobals = () => ({
    tracer: unwrapTracerProvider(trace.getTracerProvider()),
    meter: metrics.getMeterProvider(),
    logger: logs.getLoggerProvider(),
    config: readProperty(globalThis, OTEL_GLOBAL_CONFIG_KEY),
    context: readOtelGlobal('context'),
    propagation: readOtelGlobal('propagation'),
    diag: readOtelGlobal('diag'),
});

const resolveOwnership = (before: ReturnType<typeof snapshotGlobals>) => {
    const installed = snapshotGlobals();
    const ownsTrace = installed.tracer !== before.tracer;
    const ownsMetrics = installed.meter !== before.meter;
    const ownsLogs = installed.logger !== before.logger;
    const ownsConfig = installed.config !== undefined && installed.config !== before.config;
    const ownsContext = installed.context !== undefined && installed.context !== before.context;
    const ownsPropagation = installed.propagation !== undefined && installed.propagation !== before.propagation;
    const started = ownsTrace || ownsMetrics || ownsLogs || ownsConfig;
    const cleanup = (installedDiag: unknown) => {
        if (ownsTrace && unwrapTracerProvider(trace.getTracerProvider()) === installed.tracer) {
            trace.disable();
        }
        if (ownsMetrics && metrics.getMeterProvider() === installed.meter) {
            metrics.disable();
        }
        if (ownsLogs && logs.getLoggerProvider() === installed.logger) {
            logs.disable();
        }
        if (ownsConfig && readProperty(globalThis, OTEL_GLOBAL_CONFIG_KEY) === installed.config) {
            Reflect.deleteProperty(globalThis, OTEL_GLOBAL_CONFIG_KEY);
        }
        if (ownsPropagation && readOtelGlobal('propagation') === installed.propagation) {
            propagation.disable();
        }
        if (ownsContext && readOtelGlobal('context') === installed.context) {
            context.disable();
        }
        if (installedDiag !== undefined && readOtelGlobal('diag') === installedDiag) {
            restoreDiag(before.diag);
        }
    };
    return { started, ownsMetrics, diagChanged: installed.diag !== before.diag, installedDiag: installed.diag, cleanup };
};

const shutdownSdk = (sdk: { readonly shutdown: () => Promise<void> }, cleanup: () => void, timeout: Duration.Input) =>
    Effect.tryPromise({
        try: () => sdk.shutdown(),
        catch: (cause) => new Cause.UnknownError(cause, 'OpenTelemetry SDK shutdown failed'),
    }).pipe(
        Effect.ignore({ log: 'Warn', message: 'OpenTelemetry SDK shutdown failed' }),
        Effect.interruptible,
        Effect.timeoutOrElse({
            duration: timeout,
            orElse: () => Effect.logWarning('OpenTelemetry SDK shutdown timed out'),
        }),
        Effect.ensuring(Effect.sync(cleanup)),
    );

const acquireSdk = (config: { readonly start: () => { readonly shutdown: () => Promise<void> }; readonly diagnostics: DiagLogger; readonly diagLevel: () => DiagLogLevel; readonly onMetricsStarted?: Effect.Effect<void> | undefined; readonly shutdownTimeout: Duration.Input }) =>
    Effect.acquireRelease(
        Effect.gen(function* () {
            const before = snapshotGlobals();
            const sdk = config.start();
            const ownership = resolveOwnership(before);
            if (!ownership.started) {
                yield* shutdownSdk(sdk, () => ownership.cleanup(ownership.diagChanged ? ownership.installedDiag : undefined), config.shutdownTimeout);
                return { sdk, started: false, cleanup: Function.constVoid };
            }
            diag.setLogger(config.diagnostics, { logLevel: config.diagLevel(), suppressOverrideMessage: true });
            const installedDiag = readOtelGlobal('diag');
            if (ownership.ownsMetrics && config.onMetricsStarted !== undefined) {
                yield* config.onMetricsStarted;
            }
            return { sdk, started: true, cleanup: () => ownership.cleanup(installedDiag) };
        }),
        ({ sdk, started, cleanup }) => (started ? shutdownSdk(sdk, cleanup, config.shutdownTimeout) : Effect.void),
    );

const registerSdkInstrumentations = Effect.fnUntraced(function* (instrumentations: StartSdkFromEnvOptions['instrumentations']) {
    const flat = instrumentations?.flat() ?? [];
    if (flat.length === 0) {
        return;
    }
    const { registerInstrumentations } = yield* Effect.promise(() => import('@opentelemetry/instrumentation'));
    yield* Effect.acquireRelease(
        Effect.sync(() => registerInstrumentations({ instrumentations: flat })),
        (unregister) => Effect.sync(unregister),
    );
});

const makeSystemLogger = (self: ReturnType<typeof LogRecord.make>, subsystem: string, write: Effect.Success<ReturnType<SystemLog['Service']['open']>>) =>
    Logger.make((entry: Logger.Options<unknown>) => {
        if (entry.logLevel !== 'All' && entry.logLevel !== 'None') {
            const record = self.log(entry);
            write(record.scope ?? subsystem, entry.logLevel, () => LogRecord.formatText(record));
        }
    });

const makeTtyMirror = () => {
    const pretty = Logger.consolePrettyTty();
    return Logger.make((entry: Logger.Options<unknown>) => {
        if (LogLevel.isGreaterThanOrEqualTo(entry.logLevel, 'Warn')) {
            pretty.log(entry);
        }
    });
};

const readMetricProtocol = Effect.fnUntraced(function* (): Effect.fn.Return<keyof typeof METRIC_EXPORTERS> {
    const raw = yield* Config.schema(NonEmptyToken, 'OTEL_EXPORTER_OTLP_METRICS_PROTOCOL').pipe(Config.orElse(Function.constant(Config.schema(NonEmptyToken, 'OTEL_EXPORTER_OTLP_PROTOCOL'))), Effect.option);
    if (Option.isNone(raw)) {
        return 'http/protobuf';
    }
    if (Schema.is(MetricProtocol)(raw.value)) {
        return raw.value;
    }
    yield* Effect.logWarning('OTEL_EXPORTER_OTLP_METRICS_PROTOCOL unrecognized, using http/protobuf').pipe(Effect.annotateLogs({ protocol: raw.value }));
    return 'http/protobuf';
});

const createOtlpMetricExporter = Effect.fnUntraced(function* () {
    const protocol = yield* readMetricProtocol();
    return yield* Effect.tryPromise({
        try: METRIC_EXPORTERS[protocol],
        catch: (cause) => new Cause.UnknownError(cause, 'OTLP metric exporter failed to initialize'),
    }).pipe(
        Effect.tapError((error) => Effect.logWarning('OTLP metric exporter failed to initialize', Cause.fail(error)).pipe(Effect.annotateLogs({ protocol }))),
        Effect.option,
    );
});

const createPrometheusReader = Effect.fnUntraced(function* (producer: MetricProducer) {
    const [{ PrometheusExporter }, host, port] = yield* Effect.all([Effect.promise(() => import('@opentelemetry/exporter-prometheus')), readPrometheusHost, readPrometheusPort], { concurrency: 'unbounded' });
    const exporter = new PrometheusExporter({
        ...(Option.isSome(host) ? { host: host.value } : undefined),
        ...(Option.isSome(port) ? { port: port.value } : undefined),
        metricProducers: [producer],
        preventServerStart: true,
    });
    const start = Effect.tryPromise({
        try: () => exporter.startServer(),
        catch: (cause) => new Cause.UnknownError(cause, 'Prometheus exporter server failed to start'),
    }).pipe(Effect.ignore({ log: 'Warn', message: 'Prometheus exporter server failed to start' }));
    return { reader: exporter, start };
});

const buildMetricReaders = Effect.fnUntraced(function* (names: readonly string[]) {
    if (Array.isReadonlyArrayEmpty(names)) {
        return { readers: Array.empty<IMetricReader>(), start: Effect.void };
    }
    const hasPrometheus = Array.contains(names, 'prometheus');
    const hasConsole = Array.contains(names, 'console');
    const hasOtlp = Array.contains(names, 'otlp');
    const [{ ConsoleMetricExporter, PeriodicExportingMetricReader }, { makeProducer }] = yield* Effect.all([Effect.promise(() => import('@opentelemetry/sdk-metrics')), Effect.promise(() => import('@effect/opentelemetry/OtelMetrics'))], { concurrency: 'unbounded' });
    const [interval, timeout] = hasConsole || hasOtlp ? yield* Effect.all([readPositiveInt('OTEL_METRIC_EXPORT_INTERVAL', 60_000), readPositiveInt('OTEL_METRIC_EXPORT_TIMEOUT', 30_000)]) : [60_000, 30_000];
    const timing = { exportIntervalMillis: interval, exportTimeoutMillis: Math.min(timeout, interval) };
    const makeEffectProducer = (preference: TemporalityPreference) => makeProducer(preference).pipe(Effect.provide(layerEmpty));
    const prometheus = hasPrometheus ? Option.some(yield* createPrometheusReader(yield* makeEffectProducer('cumulative'))) : Option.none();
    const consoleReader = hasConsole ? Option.some<IMetricReader>(new PeriodicExportingMetricReader({ exporter: new ConsoleMetricExporter(), metricProducers: [yield* makeEffectProducer('cumulative')], ...timing })) : Option.none();
    const otlpExporter = hasOtlp ? yield* createOtlpMetricExporter() : Option.none<PushMetricExporter>();
    const temporality: TemporalityPreference = Option.isSome(otlpExporter) ? yield* readMetricTemporality : 'cumulative';
    const otlpReader = Option.isSome(otlpExporter) ? Option.some<IMetricReader>(new PeriodicExportingMetricReader({ exporter: otlpExporter.value, metricProducers: [yield* makeEffectProducer(temporality)], ...timing })) : Option.none();
    const readers = [...Option.toArray(Option.map(prometheus, Struct.get('reader'))), ...Option.toArray(consoleReader), ...Option.toArray(otlpReader)];
    return { readers, start: Option.match(prometheus, { onNone: Function.constant(Effect.void), onSome: Struct.get('start') }) };
});

const readSignalExporters = Effect.fnUntraced(function* (variable: string, supported: ReadonlySet<string>): Effect.fn.Return<readonly string[]> {
    const values = yield* Config.Array(Token, variable).pipe(Effect.map(Array.filter(String.isNonEmpty)), Effect.orElseSucceed(Array.empty<string>));
    if (Array.contains(values, 'none')) {
        return [];
    }
    const [valid, unsupported] = Array.partition(Array.dedupe(values), (name) => (supported.has(name) ? Result.succeed(name) : Result.fail(name)));
    if (Array.isReadonlyArrayNonEmpty(unsupported)) {
        yield* Effect.logWarning(`${variable} contains unsupported exporter values`).pipe(Effect.annotateLogs({ variable, unsupported }));
    }
    return valid;
});

const periodicUsesDelta = (exporter: NonNullable<NonNullable<DeclarativeConfig['meter_provider']>['readers'][number]['periodic']>['exporter'] | null | undefined) => {
    const preference = exporter?.otlp_http?.temporality_preference ?? exporter?.otlp_grpc?.temporality_preference ?? exporter?.['otlp_file/development']?.temporality_preference ?? exporter?.console?.temporality_preference;
    return preference === 'delta' || preference === 'low_memory';
};

const appendEffectProducer = (producers: readonly Record<string, object | null | undefined>[] | null | undefined, entry: Record<string, object | null | undefined>) => {
    const existing = producers ?? [];
    return existing.some((producer) => Predicate.isObject(producer) && 'effect' in producer) ? [...existing] : [...existing, entry];
};

const attachEffectProducers = (meterProvider: DeclarativeConfig['meter_provider'] | null) => {
    if (Predicate.isNullish(meterProvider) || !globalThis.Array.isArray(meterProvider.readers)) {
        return;
    }
    for (const reader of meterProvider.readers) {
        if (Predicate.isObject(reader.periodic)) {
            reader.periodic.producers = appendEffectProducer(reader.periodic.producers, { effect: periodicUsesDelta(reader.periodic.exporter) ? { temporality: 'delta' } : {} });
        }
        if (Predicate.isObject(reader.pull)) {
            reader.pull.producers = appendEffectProducer(reader.pull.producers, { effect: {} });
        }
    }
};

const existingResourceAttributeNames = (resource: DeclarativeConfig['resource'] | null | undefined): ReadonlySet<string> => {
    const names = new Set<string>();
    for (const attribute of resource?.attributes ?? []) {
        if (attribute.value !== null) {
            names.add(attribute.name);
        }
    }
    const list = resource?.attributes_list;
    if (Predicate.isNullish(list)) {
        return names;
    }
    const fromList: string[] = [];
    for (const pair of list.split(',').map(String.trim).filter(String.isNonEmpty)) {
        const parts = pair.split('=');
        const [rawKey, rawValue] = parts;
        const key = parts.length === 2 && rawKey !== undefined ? Option.liftThrowable(decodeURIComponent)(rawKey.trim()) : Option.none();
        const value = parts.length === 2 && rawValue !== undefined ? Option.liftThrowable(decodeURIComponent)(rawValue.trim()) : Option.none();
        if (Option.isNone(key) || key.value === '' || Option.isNone(value)) {
            return names;
        }
        fromList.push(key.value);
    }
    for (const name of fromList) {
        names.add(name);
    }
    return names;
};

const toConfigAttributeValue = (value: unknown): string | number | boolean | string[] | number[] | boolean[] | undefined => {
    if (Predicate.isString(value) || Predicate.isNumber(value) || Predicate.isBoolean(value)) {
        return value;
    }
    if (!globalThis.Array.isArray(value)) {
        return undefined;
    }
    const items = value.filter(Predicate.isNotNullish);
    if (items.every(Predicate.isString)) {
        return items;
    }
    if (items.every(Predicate.isNumber)) {
        return items;
    }
    return items.every(Predicate.isBoolean) ? items : undefined;
};

const customizeDeclarativeConfig = (resource: NodeOptions['resource'], onInspect: (state: { readonly disabled: boolean; readonly logLevel: DeclarativeConfig['log_level'] }) => void) => (config: DeclarativeConfig) => {
    const disabled = config.disabled === true;
    onInspect({ disabled, logLevel: config.log_level });
    if (disabled) {
        return;
    }
    attachEffectProducers(config.meter_provider);
    const existing = existingResourceAttributeNames(config.resource);
    const candidates: Record.ReadonlyRecord<string, unknown> = {
        ...resource.attributes,
        [ATTR_SERVICE_NAME]: resource.serviceName,
        ...(resource.serviceVersion === undefined || resource.serviceVersion === '' ? undefined : { [ATTR_SERVICE_VERSION]: resource.serviceVersion }),
    };
    const desired = Record.filterMap(candidates, (raw, name) => {
        if (existing.has(name)) {
            return Result.failVoid;
        }
        const value = toConfigAttributeValue(raw);
        return value === undefined ? Result.failVoid : Result.succeed(value);
    });
    const additions = Record.collect(desired, (name, value) => ({ name, value }));
    if (additions.length > 0) {
        const attributes = [...(config.resource?.attributes ?? []), ...additions];
        Object.assign(config, { resource: { ...config.resource, attributes } });
    }
};

const wireActiveSignals = Effect.fnUntraced(function* (metricsOption: NodeOptions['metrics']) {
    const [sdkTrace, sdkMetrics, sdkLogs] = yield* Effect.all([Effect.promise(() => import('@opentelemetry/sdk-trace')), Effect.promise(() => import('@opentelemetry/sdk-metrics')), Effect.promise(() => import('@opentelemetry/sdk-logs'))], { concurrency: 'unbounded' });
    const hasTraces = unwrapTracerProvider(trace.getTracerProvider()) instanceof sdkTrace.TracerProvider;
    const hasMetrics = metrics.getMeterProvider() instanceof sdkMetrics.MeterProvider;
    const loggerProvider = logs.getLoggerProvider();
    const activeLoggerProvider = loggerProvider instanceof sdkLogs.LoggerProvider ? loggerProvider : undefined;
    const logged = activeLoggerProvider === undefined ? Layer.empty : yield* Effect.promise(() => import('@effect/opentelemetry/OtelLogger')).pipe(Effect.map((otelLogger) => Layer.provide(otelLogger.layer({}), Layer.succeed(otelLogger.OtelLoggerProvider, activeLoggerProvider))));
    const metered = hasMetrics && metricsOption !== false ? NodeMetrics.layer(metricsOption) : Layer.empty;
    return Layer.mergeAll(hasTraces ? layerGlobal : Layer.empty, metered, logged);
});

const reportScopeFailure = Effect.fnUntraced(function* (exit: Exit.Exit<unknown, unknown>) {
    if (!Exit.isFailure(exit) || isInterrupted(exit)) {
        return;
    }
    const squashed = Cause.squash(exit.cause);
    if (!Runtime.getErrorReported(squashed)) {
        return;
    }
    yield* Effect.logError(exit.cause);
    if (Predicate.isObject(squashed)) {
        Reflect.set(squashed, Runtime.errorReported, false);
    }
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const envContextLayer = Layer.unwrap(
    Effect.sync(() => {
        const getter = new EnvironmentGetter();
        const spanContext = trace.getSpanContext(new W3CTraceContextPropagator().extract(ROOT_CONTEXT, undefined, getter));
        const spanLayer = spanContext === undefined ? Layer.empty : Layer.parentSpan(makeExternalSpan(spanContext));
        const baggageHeader = getter.get(undefined, 'baggage');
        const baggage = baggageHeader === undefined ? undefined : HttpTraceContext.baggageFromHeader(baggageHeader);
        const baggageLayer = baggage !== undefined && baggage.size > 0 ? Layer.succeed(HttpTraceContext.CurrentBaggage, baggage) : Layer.empty;
        return Layer.merge(spanLayer, baggageLayer);
    }),
);

const startFromConfigFile = Effect.fnUntraced(function* (configFile: string, options: NodeOptions, shutdownTimeout: Duration.Input) {
    const [local, diagLevel, { startNodeSdk }, { makeProducer }] = yield* Effect.all([Effect.context<never>(), readDiagLevel, Effect.promise(() => import('@opentelemetry/sdk-node')), Effect.promise(() => import('@effect/opentelemetry/OtelMetrics'))], { concurrency: 'unbounded' });
    const inspected: { customized: boolean; disabled: boolean; logLevel: DeclarativeConfig['log_level'] } = { customized: false, disabled: false, logLevel: undefined };
    const componentProviderRegistries: NonNullable<StartSdkFromConfigOptions['componentProviderRegistries']> = [
        {
            MetricProducer: {
                effect: (_reg, props) => Effect.runSyncWith(local)(makeProducer(props['temporality'] === 'delta' ? 'delta' : 'cumulative').pipe(Effect.provide(layerEmpty))),
            },
        },
    ];
    const customizeConfig = customizeDeclarativeConfig(options.resource, ({ disabled, logLevel }) => {
        inspected.customized = true;
        inspected.disabled = disabled;
        inspected.logLevel = logLevel;
    });
    const acquired = yield* acquireSdk({
        start: () => startNodeSdk({ componentProviderRegistries, customizeConfig }),
        diagnostics: createDiagLogger(local),
        diagLevel: () => diagLevelFromConfig(inspected.logLevel, diagLevel),
        shutdownTimeout,
    });
    if (inspected.disabled) {
        return Layer.empty;
    }
    if (!inspected.customized) {
        yield* Effect.logWarning('OpenTelemetry config file failed to load, SDK disabled').pipe(Effect.annotateLogs({ configFile }));
        return Layer.empty;
    }
    if (!acquired.started) {
        yield* Effect.logWarning('OpenTelemetry SDK failed to initialize from config file').pipe(Effect.annotateLogs({ configFile }));
        return Layer.empty;
    }
    yield* registerSdkInstrumentations(options.sdk?.instrumentations);
    return yield* wireActiveSignals(options.metrics);
});

const startFromEnv = Effect.fnUntraced(function* (options: NodeOptions, shutdownTimeout: Duration.Input) {
    if (yield* Effect.isSuccess(Config.schema(Token, 'OTEL_SDK_DISABLED').pipe(Effect.filterOrFail(Equal.equals('true'))))) {
        return Layer.empty;
    }
    const named = yield* Effect.all({
        traces: readSignalExporters('OTEL_TRACES_EXPORTER', SUPPORTED_SIGNAL_EXPORTERS.traces),
        metrics: readSignalExporters('OTEL_METRICS_EXPORTER', SUPPORTED_SIGNAL_EXPORTERS.metrics),
        logs: readSignalExporters('OTEL_LOGS_EXPORTER', SUPPORTED_SIGNAL_EXPORTERS.logs),
    });
    const { instrumentations, ...envSdkOverrides } = options.sdk ?? {};
    const hasTraces = envSdkOverrides.spanProcessors === undefined ? Array.isReadonlyArrayNonEmpty(named.traces) : envSdkOverrides.spanProcessors.length > 0;
    const hasMetrics = envSdkOverrides.metricReaders === undefined ? Array.isReadonlyArrayNonEmpty(named.metrics) : envSdkOverrides.metricReaders.length > 0;
    const hasLogs = envSdkOverrides.logRecordProcessors === undefined ? Array.isReadonlyArrayNonEmpty(named.logs) : envSdkOverrides.logRecordProcessors.length > 0;
    if (!hasTraces && !hasMetrics && !hasLogs) {
        return Layer.empty;
    }
    const [local, diagLevel, { startNodeSdk }] = yield* Effect.all([Effect.context<never>(), readDiagLevel, Effect.promise(() => import('@opentelemetry/sdk-node'))], { concurrency: 'unbounded' });
    const builtMetrics = envSdkOverrides.metricReaders === undefined ? yield* buildMetricReaders(named.metrics) : { readers: Array.empty<IMetricReader>(), start: Effect.void };
    if (!hasTraces && !hasLogs && envSdkOverrides.metricReaders === undefined && builtMetrics.readers.length === 0) {
        return Layer.empty;
    }
    const overrideLogLevel = envSdkOverrides.logLevel?.trim();
    const effectiveDiagLevel = overrideLogLevel === undefined || overrideLogLevel === '' ? diagLevel : (diagLogLevelFromString(overrideLogLevel) ?? diagLevel);
    const resourceAttributes = { ...configToAttributes(options.resource), ...envSdkOverrides.resourceAttributes };
    const acquired = yield* acquireSdk({
        start: () =>
            startNodeSdk({
                ...envSdkOverrides,
                logLevel: DiagLogLevel[Math.min(effectiveDiagLevel, DiagLogLevel.WARN)] ?? 'WARN',
                resourceAttributes,
                ...(envSdkOverrides.metricReaders === undefined ? { metricReaders: builtMetrics.readers } : undefined),
                ...(hasTraces || envSdkOverrides.spanProcessors !== undefined ? undefined : { spanProcessors: [] }),
                ...(hasLogs || envSdkOverrides.logRecordProcessors !== undefined ? undefined : { logRecordProcessors: [] }),
            }),
        diagnostics: createDiagLogger(local),
        diagLevel: Function.constant(effectiveDiagLevel),
        onMetricsStarted: builtMetrics.start,
        shutdownTimeout,
    });
    if (!acquired.started) {
        return Layer.empty;
    }
    yield* registerSdkInstrumentations(instrumentations);
    return yield* wireActiveSignals(options.metrics);
});

const nodeSdkLayer = Effect.fnUntraced(function* (options: NodeOptions) {
    const shutdownTimeout = options.shutdownTimeout ?? DEFAULT_SHUTDOWN_TIMEOUT;
    const configFile = getStringFromEnv('OTEL_CONFIG_FILE');
    return configFile === undefined ? yield* startFromEnv(options, shutdownTimeout) : yield* startFromConfigFile(configFile, options, shutdownTimeout);
}, Layer.unwrap);

const processHooksLayer = (path?: string) =>
    Effect.gen(function* () {
        const services = yield* Effect.context<never>();
        const report = { compact: true, excludeEnv: true, reportOnFatalError: true, reportOnUncaughtException: true, ...(path === undefined ? { filename: 'stderr' } : { directory: dirname(path), filename: `${parse(path).name}.report.json` }) };
        const before = Struct.pick(process.report, Struct.keys(report));
        const reportUncaught = (...[error, origin]: ProcessEventMap['uncaughtExceptionMonitor']) => Cause.die(error).pipe(Effect.logFatal, Effect.annotateLogs({ origin }), Effect.runSyncWith(services)<void, never>);
        yield* Effect.acquireRelease(
            Effect.sync(() => Object.assign(process.report, report)),
            Function.constant(Effect.sync(() => Object.assign(process.report, before))),
        );
        yield* Effect.acquireRelease(
            Effect.sync(() => process.on('uncaughtExceptionMonitor', reportUncaught)),
            Function.constant(Effect.sync(() => process.removeListener('uncaughtExceptionMonitor', reportUncaught))),
        );
        yield* Effect.addFinalizer(reportScopeFailure);
    }).pipe(Layer.effectDiscard);

const systemAndFilterLayer = Effect.fnUntraced(function* (record: ReturnType<typeof LogRecord.make>, serviceName: string, level: LogLevel.LogLevel, filter: Record.ReadonlyRecord<string, LogLevel.LogLevel>) {
    const service = yield* Effect.serviceOption(SystemLog);
    const write = Option.isSome(service) ? yield* Effect.option(Effect.tapError(service.value.open(serviceName), (error) => Effect.logWarning('system log unavailable', Cause.fail(error)))) : Option.none();
    return Option.isSome(write) ? Layer.merge(Logger.layer([makeSystemLogger(record, serviceName, write.value)], { mergeWithExisting: true }), Layer.succeed(References.MinimumLogLevel, 'Trace')).pipe(Layer.provideMerge(LogFilter.layer(level, filter, { enforceFloor: true }))) : LogFilter.layer(level, filter);
}, Layer.unwrap);

const layer = (options: NodeOptions): Layer.Layer<never> => {
    const { resource, file } = options;
    const level = options.level ?? References.MinimumLogLevel.defaultValue();
    const filter = options.filter ?? {};
    const record = LogRecord.make({ ...resource, attributes: { [ATTR_PROCESS_PID]: process.pid, ...resource.attributes } });
    const json = Logger.map(record, Formatter.formatJson);
    const defaultSinks: readonly Sink[] = file === undefined ? [Logger.withConsoleError(json)] : [(file.rotation ?? RotatingFile.make({})).toLogger(json, file.path), ...(process.stderr.isTTY ? [makeTtyMirror()] : [])];
    const sinks = options.sinks ?? defaultSinks;
    return processHooksLayer(file?.path).pipe(Layer.provideMerge(systemAndFilterLayer(record, resource.serviceName, level, filter)), Layer.provideMerge(nodeSdkLayer(options)), Layer.provideMerge([LogRecord.layer(sinks), Layer.succeed(Logger.LogToStderr, true), envContextLayer]));
};

const layerFromConfig = Effect.fnUntraced(function* (options: NodeConfigOptions): Effect.fn.Return<Layer.Layer<never>> {
    const { resource, target, level, filter, file, rotation, sinks, metrics: metricsOption, sdk, shutdownTimeout } = options;
    const results = yield* Effect.all(
        {
            level: readLogSetting('level', Config.schema(LogFilter.Level)),
            filter: readLogSetting('filter', Config.schema(FilterConfig)),
            target: readLogSetting('target', Config.schema(Target)),
            size: readLogSetting('size', Config.schema(RotatingFile.Size)),
            age: readLogSetting('age', Config.schema(RotatingFile.Age)),
            backups: readLogSetting('backups', Config.schema(RotatingFile.Backups)),
        },
        { mode: 'result' },
    );
    const sizeOption = readOption(results.size);
    const ageOption = readOption(results.age);
    const backupsOption = readOption(results.backups);
    const resolvedRotation =
        Option.isNone(sizeOption) && Option.isNone(ageOption) && Option.isNone(backupsOption)
            ? rotation
            : RotatingFile.make({
                  ...(rotation === undefined ? undefined : Struct.pick(rotation, Struct.keys(RotatingFile.fields))),
                  ...Option.getOrUndefined(Option.map(sizeOption, (size) => ({ size }))),
                  ...Option.getOrUndefined(Option.map(ageOption, (age) => ({ age }))),
                  ...Option.getOrUndefined(Option.map(backupsOption, (backups) => ({ backups }))),
              });
    const resolvedTarget = Option.getOrElse(readOption(results.target), Function.constant(target));
    const base = layer({
        resource,
        level: level ?? Option.getOrElse(readOption(results.level), References.MinimumLogLevel.defaultValue),
        filter: { ...filter, ...Option.getOrElse(readOption(results.filter), Record.empty<string, LogLevel.LogLevel>) },
        ...(resolvedTarget === 'stderr' ? undefined : { file: { path: file ?? join(envPaths(resource.serviceName, { suffix: '' }).log, `${resource.serviceName}.log`), ...(resolvedRotation === undefined ? undefined : { rotation: resolvedRotation }) } }),
        ...(sinks === undefined ? undefined : { sinks }),
        ...(metricsOption === undefined ? undefined : { metrics: metricsOption }),
        ...(sdk === undefined ? undefined : { sdk }),
        ...(shutdownTimeout === undefined ? undefined : { shutdownTimeout }),
    });
    return Effect.forEach(
        Record.toEntries(Record.filterMap(results, (result) => (result._tag === 'Failure' ? Result.succeed(result.failure) : Result.failVoid))),
        Effect.fnUntraced(function* ([setting, error]) {
            const value = yield* Effect.option(Config.String(setting).pipe(Config.nested('log')));
            yield* Effect.annotateLogs(Effect.logWarning('setting value unrecognized, default kept', Cause.fail(error)), { variable: `log.${setting}`, ...Record.getSomes({ value }) });
        }),
        { discard: true },
    ).pipe(Effect.andThen(Effect.addFinalizer((exit) => (isInterrupted(exit) ? Effect.logInfo('process interrupted') : Effect.void))), Layer.effectDiscard, Layer.provideMerge(base));
}, Layer.unwrap);

const teardown: Runtime.Teardown = (exit, onExit) => (isInterrupted(exit) ? onExit(0) : Runtime.defaultTeardown(exit, onExit));

const NodeTelemetry = { layer, layerFromConfig, teardown };

// --- [EXPORTS] -------------------------------------------------------------------------

export { NodeTelemetry };
