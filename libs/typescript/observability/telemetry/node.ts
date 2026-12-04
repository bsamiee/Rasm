import { dirname, join, parse } from 'node:path';
import process, { type ProcessEventMap } from 'node:process';
import type { TemporalityPreference } from '@effect/opentelemetry/OtelMetrics';
import { layerGlobal, makeExternalSpan } from '@effect/opentelemetry/OtelTracer';
import { configToAttributes, layerEmpty } from '@effect/opentelemetry/Resource';
import { context, type DiagLogger, DiagLogLevel, diag, logs, metrics, propagation, ROOT_CONTEXT, type TracerProvider, trace } from '@opentelemetry/api';
import { diagLogLevelFromString, W3CTraceContextPropagator } from '@opentelemetry/core';
import { EnvironmentGetter } from '@opentelemetry/propagator-env-carrier';
import type { IMetricReader, MetricProducer, PushMetricExporter } from '@opentelemetry/sdk-metrics';
import type { StartSdkFromConfigOptions, StartSdkFromEnvOptions } from '@opentelemetry/sdk-node';
import { ATTR_SERVICE_NAME, ATTR_SERVICE_VERSION } from '@opentelemetry/semantic-conventions';
import { ATTR_PROCESS_PID } from '@opentelemetry/semantic-conventions/incubating';
import { Array, Cause, Config, Context, Duration, Effect, Equal, Exit, Formatter, Function, flow, Layer, Logger, LogLevel, Option, Predicate, Record, References, Result, Runtime, Schema, SchemaGetter, SchemaTransformation, type Scope, String, Struct } from 'effect';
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

interface FileOptions {
    readonly path: string;
    readonly rotation?: RotatingFile | undefined;
}

interface NodeOptions {
    readonly resource: Parameters<typeof configToAttributes>[0];
    readonly level?: LogLevel.LogLevel | undefined;
    readonly filter?: Record.ReadonlyRecord<string, LogLevel.LogLevel> | undefined;
    readonly file?: FileOptions | undefined;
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

interface MetricTiming {
    readonly exportIntervalMillis: number;
    readonly exportTimeoutMillis: number;
}

interface BuiltMetrics {
    readonly readers: IMetricReader[];
    readonly start: Effect.Effect<void>;
}

interface GlobalSnapshot {
    readonly tracer: TracerProvider;
    readonly meter: ReturnType<typeof metrics.getMeterProvider>;
    readonly logger: ReturnType<typeof logs.getLoggerProvider>;
    readonly hadConfig: boolean;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_SHUTDOWN_TIMEOUT = Duration.seconds(3);
const DIAG_DEDUPE_LIMIT = 256;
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

const DEFAULT_METRIC_EXPORTER = Effect.promise((): Promise<PushMetricExporter> => import('@opentelemetry/exporter-metrics-otlp-proto').then(({ OTLPMetricExporter }) => new OTLPMetricExporter()));
const METRIC_EXPORTERS: Record.ReadonlyRecord<string, Effect.Effect<PushMetricExporter>> = {
    grpc: Effect.promise(() => import('@opentelemetry/exporter-metrics-otlp-grpc').then(({ OTLPMetricExporter }) => new OTLPMetricExporter())),
    'http/json': Effect.promise(() => import('@opentelemetry/exporter-metrics-otlp-http').then(({ OTLPMetricExporter }) => new OTLPMetricExporter())),
    'http/protobuf': DEFAULT_METRIC_EXPORTER,
};

// --- [MODELS] --------------------------------------------------------------------------

const Token = Schema.Trim.pipe(Schema.decode(SchemaTransformation.toLowerCase()));
const NonEmptyText = Schema.Trim.check(Schema.isNonEmpty());
const NonEmptyToken = Token.check(Schema.isNonEmpty());
const PositiveInt = Schema.Trim.pipe(Schema.decodeTo(Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(0))));
const Port = PositiveInt.check(Schema.isLessThanOrEqualTo(65_535));
const Target = Token.pipe(Schema.decodeTo(Schema.Literals(['file', 'stderr'])));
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

const readDiagLevel = Config.schema(NonEmptyToken, 'OTEL_LOG_LEVEL').pipe(Effect.map(diagLogLevelFromString), Effect.filterOrFail(Predicate.isNotUndefined), Effect.orElseSucceed(Function.constant(DiagLogLevel.WARN)));
const readMetricExporter = Config.schema(NonEmptyToken, 'OTEL_EXPORTER_OTLP_METRICS_PROTOCOL').pipe(
    Config.orElse(Function.constant(Config.schema(NonEmptyToken, 'OTEL_EXPORTER_OTLP_PROTOCOL'))),
    Effect.map((value) => METRIC_EXPORTERS[value] ?? DEFAULT_METRIC_EXPORTER),
    Effect.orElseSucceed(Function.constant(DEFAULT_METRIC_EXPORTER)),
);
const readMetricTemporality = Config.schema(NonEmptyToken, 'OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE').pipe(
    Effect.map((value): TemporalityPreference => (value === 'delta' || value === 'lowmemory' ? 'delta' : 'cumulative')),
    Effect.orElseSucceed(Function.constant<TemporalityPreference>('cumulative')),
);
const readConfigFile = Config.schema(NonEmptyText, 'OTEL_CONFIG_FILE').pipe(Effect.option);
const readPrometheusHost = Config.schema(NonEmptyText, 'OTEL_EXPORTER_PROMETHEUS_HOST').pipe(Effect.option);
const readPrometheusPort = Config.option(Config.schema(Port, 'OTEL_EXPORTER_PROMETHEUS_PORT')).pipe(
    Effect.tapError((error) => Effect.logWarning('OTEL_EXPORTER_PROMETHEUS_PORT invalid, using default', Cause.fail(error))),
    Effect.orElseSucceed(Option.none<number>),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isInterrupted = <A, E>(exit: Exit.Exit<A, E>) => Exit.isFailure(exit) && Cause.hasInterruptsOnly(exit.cause);

const hasDelegate = (provider: TracerProvider): provider is TracerProvider & { readonly getDelegate: () => TracerProvider } => Predicate.hasProperty(provider, 'getDelegate') && Predicate.isFunction(provider.getDelegate);

const unwrapTracerProvider = (provider: TracerProvider) => (hasDelegate(provider) ? provider.getDelegate() : provider);

const readPositiveInt = (variable: string, fallback: number) => Config.schema(PositiveInt, variable).pipe(Effect.orElseSucceed(Function.constant(fallback)));

const readLogSetting = <A>(setting: string, config: Config.Config<A>) => config.pipe(Config.option, Config.nested(setting), Config.nested('log'));

const readOption = <A>(result: Result.Result<Option.Option<A>, Config.ConfigError>): Option.Option<A> => Result.getOrElse(result, Option.none);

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
        const key = `${severity}:${message}`;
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

const snapshotGlobals = (): GlobalSnapshot => ({
    tracer: unwrapTracerProvider(trace.getTracerProvider()),
    meter: metrics.getMeterProvider(),
    logger: logs.getLoggerProvider(),
    hadConfig: OTEL_GLOBAL_CONFIG_KEY in globalThis,
});

const resolveOwnership = (before: GlobalSnapshot) => {
    const installedTracer = unwrapTracerProvider(trace.getTracerProvider());
    const installedMeter = metrics.getMeterProvider();
    const installedLogger = logs.getLoggerProvider();
    const ownsTrace = installedTracer !== before.tracer;
    const ownsMetrics = installedMeter !== before.meter;
    const ownsLogs = installedLogger !== before.logger;
    const ownsConfig = !before.hadConfig && OTEL_GLOBAL_CONFIG_KEY in globalThis;
    const started = ownsTrace || ownsMetrics || ownsLogs || ownsConfig;
    const cleanup = () => {
        if (ownsTrace && unwrapTracerProvider(trace.getTracerProvider()) === installedTracer) {
            trace.disable();
        }
        if (ownsMetrics && metrics.getMeterProvider() === installedMeter) {
            metrics.disable();
        }
        if (ownsLogs && logs.getLoggerProvider() === installedLogger) {
            logs.disable();
        }
        if (ownsConfig) {
            Reflect.deleteProperty(globalThis, OTEL_GLOBAL_CONFIG_KEY);
        }
        if (started) {
            propagation.disable();
            context.disable();
        }
        diag.disable();
    };
    return { started, cleanup };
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

const buildMetricReaders = Effect.fnUntraced(function* (names: readonly string[], timing: MetricTiming): Effect.fn.Return<BuiltMetrics> {
    const targets = Array.dedupe(names);
    if (Array.isReadonlyArrayEmpty(targets)) {
        return { readers: [], start: Effect.void };
    }
    const [{ ConsoleMetricExporter, PeriodicExportingMetricReader }, { makeProducer }, otlpExporter, temporality] = yield* Effect.all([Effect.promise(() => import('@opentelemetry/sdk-metrics')), Effect.promise(() => import('@effect/opentelemetry/OtelMetrics')), readMetricExporter, readMetricTemporality], {
        concurrency: 'unbounded',
    });
    const makeEffectProducer = (preference: TemporalityPreference) => makeProducer(preference).pipe(Effect.provide(layerEmpty));
    const readers: IMetricReader[] = [];
    const starters: Effect.Effect<void>[] = [];
    for (const target of targets) {
        if (target === 'prometheus') {
            const built = yield* createPrometheusReader(yield* makeEffectProducer('cumulative'));
            readers.push(built.reader);
            starters.push(built.start);
        } else if (target === 'console') {
            readers.push(new PeriodicExportingMetricReader({ exporter: new ConsoleMetricExporter(), metricProducers: [yield* makeEffectProducer('cumulative')], ...timing }));
        } else {
            readers.push(new PeriodicExportingMetricReader({ exporter: yield* otlpExporter, metricProducers: [yield* makeEffectProducer(temporality)], ...timing }));
        }
    }
    return { readers, start: Effect.all(starters, { concurrency: 'unbounded', discard: true }) };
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

const hasResourceAttribute = (resource: DeclarativeConfig['resource'] | null, name: string) => {
    const inAttributes = resource?.attributes?.some((attribute) => attribute.name === name && attribute.value !== null) === true;
    const inList =
        resource?.attributes_list?.split(',').some((entry) => {
            const separator = entry.indexOf('=');
            return separator > 0 && entry.slice(0, separator).trim() === name;
        }) === true;
    return inAttributes || inList;
};

const customizeDeclarativeConfig = (resource: NodeOptions['resource'], onInspect: (state: { readonly disabled: boolean; readonly logLevel: DeclarativeConfig['log_level'] }) => void) => (config: DeclarativeConfig) => {
    const disabled = config.disabled === true;
    onInspect({ disabled, logLevel: config.log_level });
    if (disabled) {
        return;
    }
    attachEffectProducers(config.meter_provider);
    const additions = [
        ...(hasResourceAttribute(config.resource, ATTR_SERVICE_NAME) ? [] : [{ name: ATTR_SERVICE_NAME, value: resource.serviceName }]),
        ...(resource.serviceVersion === undefined || resource.serviceVersion === '' || hasResourceAttribute(config.resource, ATTR_SERVICE_VERSION) ? [] : [{ name: ATTR_SERVICE_VERSION, value: resource.serviceVersion }]),
    ];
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
        const spanLayer = Option.match(Option.fromUndefinedOr(trace.getSpanContext(new W3CTraceContextPropagator().extract(ROOT_CONTEXT, undefined, getter))), {
            onNone: Function.constant(Layer.empty),
            onSome: flow(makeExternalSpan, Layer.parentSpan),
        });
        const baggageHeader = getter.get(undefined, 'baggage');
        const baggage = baggageHeader === undefined ? undefined : HttpTraceContext.baggageFromHeader(baggageHeader);
        const baggageLayer = baggage !== undefined && baggage.size > 0 ? Layer.succeed(HttpTraceContext.CurrentBaggage, baggage) : Layer.empty;
        return Layer.merge(spanLayer, baggageLayer);
    }),
);

const startFromConfigFile = Effect.fnUntraced(function* (configFile: string, options: NodeOptions, shutdownTimeout: Duration.Input) {
    const [local, diagLevel, { startNodeSdk }, { makeProducer }] = yield* Effect.all([Effect.context<never>(), readDiagLevel, Effect.promise(() => import('@opentelemetry/sdk-node')), Effect.promise(() => import('@effect/opentelemetry/OtelMetrics'))], { concurrency: 'unbounded' });
    const diagnostics = createDiagLogger(local);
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
    const acquired = yield* Effect.acquireRelease(
        Effect.sync(() => {
            const before = snapshotGlobals();
            const sdk = startNodeSdk({ componentProviderRegistries, customizeConfig });
            const { started, cleanup } = resolveOwnership(before);
            if (!inspected.disabled && started) {
                diag.setLogger(diagnostics, { logLevel: diagLevelFromConfig(inspected.logLevel, diagLevel), suppressOverrideMessage: true });
            } else if (!inspected.disabled) {
                diag.disable();
            }
            return { sdk, started, cleanup };
        }),
        ({ sdk, started, cleanup }) => (started ? shutdownSdk(sdk, cleanup, shutdownTimeout) : Effect.void),
    );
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
    const [interval, timeout] = yield* Effect.all([readPositiveInt('OTEL_METRIC_EXPORT_INTERVAL', 60_000), readPositiveInt('OTEL_METRIC_EXPORT_TIMEOUT', 30_000)]);
    const timing: MetricTiming = { exportIntervalMillis: interval, exportTimeoutMillis: Math.min(timeout, interval) };
    const [local, diagLevel, { startNodeSdk }, builtMetrics] = yield* Effect.all(
        [Effect.context<never>(), readDiagLevel, Effect.promise(() => import('@opentelemetry/sdk-node')), envSdkOverrides.metricReaders === undefined ? buildMetricReaders(named.metrics, timing) : Effect.succeed<BuiltMetrics>({ readers: [], start: Effect.void })],
        { concurrency: 'unbounded' },
    );
    const effectiveDiagLevel = envSdkOverrides.logLevel === undefined ? diagLevel : (diagLogLevelFromString(envSdkOverrides.logLevel.trim()) ?? diagLevel);
    const diagnostics = createDiagLogger(local);
    const resourceAttributes = { ...configToAttributes(options.resource), ...envSdkOverrides.resourceAttributes };
    const acquired = yield* Effect.acquireRelease(
        Effect.gen(function* () {
            const before = snapshotGlobals();
            const sdk = startNodeSdk({
                ...envSdkOverrides,
                logLevel: DiagLogLevel[Math.min(effectiveDiagLevel, DiagLogLevel.WARN)] ?? 'WARN',
                resourceAttributes,
                ...(envSdkOverrides.metricReaders === undefined ? { metricReaders: builtMetrics.readers } : undefined),
                ...(hasTraces || envSdkOverrides.spanProcessors !== undefined ? undefined : { spanProcessors: [] }),
                ...(hasLogs || envSdkOverrides.logRecordProcessors !== undefined ? undefined : { logRecordProcessors: [] }),
            });
            const { started, cleanup } = resolveOwnership(before);
            if (started) {
                diag.setLogger(diagnostics, { logLevel: effectiveDiagLevel, suppressOverrideMessage: true });
                yield* builtMetrics.start;
            } else {
                diag.disable();
            }
            return { sdk, started, cleanup };
        }),
        ({ sdk, started, cleanup }) => (started ? shutdownSdk(sdk, cleanup, shutdownTimeout) : Effect.void),
    );
    if (!acquired.started) {
        return Layer.empty;
    }
    yield* registerSdkInstrumentations(instrumentations);
    return yield* wireActiveSignals(options.metrics);
});

const nodeSdkLayer = Effect.fnUntraced(function* (options: NodeOptions) {
    const shutdownTimeout = options.shutdownTimeout ?? DEFAULT_SHUTDOWN_TIMEOUT;
    const configFile = yield* readConfigFile;
    return Option.isSome(configFile) ? yield* startFromConfigFile(configFile.value, options, shutdownTimeout) : yield* startFromEnv(options, shutdownTimeout);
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
    const write = Option.isSome(service) ? yield* Effect.option(Effect.tapError(service.value.open(serviceName), (error) => Effect.logWarning('system log unavailable', error))) : Option.none();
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
                  ...(rotation === undefined ? undefined : { size: rotation.size, age: rotation.age, backups: rotation.backups }),
                  ...(Option.isSome(sizeOption) ? { size: sizeOption.value } : undefined),
                  ...(Option.isSome(ageOption) ? { age: ageOption.value } : undefined),
                  ...(Option.isSome(backupsOption) ? { backups: backupsOption.value } : undefined),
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
