import { homedir } from 'node:os';
import { dirname, join, parse } from 'node:path';
import process, { type ProcessEventMap } from 'node:process';
import type { TemporalityPreference } from '@effect/opentelemetry/OtelMetrics';
import { layerGlobal, makeExternalSpan } from '@effect/opentelemetry/OtelTracer';
import { configToAttributes, layerEmpty } from '@effect/opentelemetry/Resource';
import { context, type DiagLogger, DiagLogLevel, diag, logs, metrics, propagation, ROOT_CONTEXT, type TracerProvider, trace } from '@opentelemetry/api';
import type { config as OtelConfigApi } from '@opentelemetry/api-config';
import { diagLogLevelFromString, getStringFromEnv, W3CTraceContextPropagator } from '@opentelemetry/core';
import { EnvironmentGetter } from '@opentelemetry/propagator-env-carrier';
import type { IMetricReader, MetricProducer, PushMetricExporter } from '@opentelemetry/sdk-metrics';
import type { StartSdkFromConfigOptions, StartSdkFromEnvOptions } from '@opentelemetry/sdk-node';
import { ATTR_SERVICE_NAME, ATTR_SERVICE_VERSION } from '@opentelemetry/semantic-conventions';
import { ATTR_PROCESS_PID } from '@opentelemetry/semantic-conventions/incubating';
import { Array, Cause, Config, ConfigProvider, Context, Duration, Effect, Equal, Exit, Formatter, Function, Layer, Logger, LogLevel, Option, Predicate, Record, References, Result, Runtime, Schema, SchemaTransformation, type Scope, String, Struct } from 'effect';
import { HttpTraceContext } from 'effect/http';
import { UserDirectories } from 'effect/persistence';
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
    readonly file?: { readonly path: string; readonly rotation?: Parameters<typeof RotatingFile.toLogger>[2] | undefined } | undefined;
    readonly sinks?: readonly Sink[] | undefined;
    readonly metrics?: false | Parameters<typeof NodeMetrics.layer>[0] | undefined;
    readonly sdk?: StartSdkFromEnvOptions | undefined;
    readonly shutdownTimeout?: Duration.Input | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const OTEL_GLOBAL_API_KEY = Symbol.for('opentelemetry.js.api.1');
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
const ConfigAttributeValue = Schema.Union([Schema.String, Schema.Finite, Schema.Boolean, Schema.String.pipe(Schema.Array, Schema.mutable), Schema.Finite.pipe(Schema.Array, Schema.mutable), Schema.Boolean.pipe(Schema.Array, Schema.mutable)]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveLogDirectory = (serviceName: string) => {
    const dirs = UserDirectories.make();
    const resolve = process.platform === 'darwin' ? Effect.map(dirs.home, (home) => join(home, 'Library', 'Logs', serviceName)) : dirs.state(serviceName);
    return resolve.pipe(
        Effect.catchReason('PlatformError', 'NotFound', () => {
            const home = homedir();
            return Effect.provideService(resolve, ConfigProvider.ConfigProvider, ConfigProvider.fromEnv({ env: { ...process.env, HOME: home, USERPROFILE: home } }));
        }),
        Effect.orDie,
    );
};

const readDiagLevel = Config.schema(NonEmptyToken, 'OTEL_LOG_LEVEL').pipe(Effect.map(diagLogLevelFromString), Effect.filterOrFail(Predicate.isNotUndefined), Effect.orElseSucceed(Function.constant(DiagLogLevel.WARN)));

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

const loadOptional = <A>(load: () => Promise<A>, message: string) =>
    Effect.tryPromise({
        try: load,
        catch: (cause) => new Cause.UnknownError(cause, message),
    }).pipe(
        Effect.tapError((error) => Effect.logWarning(message, Cause.fail(error))),
        Effect.option,
    );

const createDiagLogger = (local: Context.Context<never>): DiagLogger => {
    const seen = new Set<string>();
    const run = Effect.runSyncWith(Context.add(local, References.MinimumLogLevel, 'Trace'));
    return Record.map(DIAG_LEVELS, (severity) => (message: string, ...args: unknown[]) => {
        const key = `${severity}:${Predicate.isString(message) ? message : Formatter.format(message)}`;
        if (seen.has(key)) {
            return;
        }
        const oldest = seen.size >= 256 ? seen.values().next().value : undefined;
        if (oldest !== undefined) {
            seen.delete(oldest);
        }
        seen.add(key);
        run(Effect.logWithLevel(severity)(message, ...args));
    });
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

const acquireSdk = (config: { readonly otelConfig?: typeof OtelConfigApi | undefined; readonly start: () => { readonly shutdown: () => Promise<void> }; readonly diagLevel: () => DiagLogLevel; readonly onMetricsStarted?: Effect.Effect<void> | undefined; readonly shutdownTimeout: Duration.Input }) =>
    Effect.acquireRelease(
        Effect.gen(function* () {
            const diagnostics = createDiagLogger(yield* Effect.context<never>());
            const { otelConfig } = config;
            const slots = [
                { key: 'trace', read: () => unwrapTracerProvider(trace.getTracerProvider()), disable: () => trace.disable(), countsAsStarted: true },
                { key: 'metrics', read: () => metrics.getMeterProvider(), disable: () => metrics.disable(), countsAsStarted: true },
                { key: 'logs', read: () => logs.getLoggerProvider(), disable: () => logs.disable(), countsAsStarted: true },
                ...(otelConfig === undefined ? [] : [{ key: 'config' as const, read: () => otelConfig.getConfigProvider(), disable: () => otelConfig.disable(), countsAsStarted: true }]),
                { key: 'propagation', read: () => readOtelGlobal('propagation'), disable: () => propagation.disable(), countsAsStarted: false },
                { key: 'context', read: () => readOtelGlobal('context'), disable: () => context.disable(), countsAsStarted: false },
            ] as const;
            const before = slots.map((slot) => slot.read());
            const beforeDiag = readOtelGlobal('diag');
            const sdk = config.start();
            const owned = slots.map((slot, index) => {
                const value = slot.read();
                return { slot, value, owned: value !== undefined && value !== before[index] };
            });
            const installedDiag = readOtelGlobal('diag');
            const cleanup = (activeDiag: unknown) => {
                for (const entry of owned) {
                    if (entry.owned && entry.slot.read() === entry.value) {
                        entry.slot.disable();
                    }
                }
                if (activeDiag === undefined || readOtelGlobal('diag') !== activeDiag) {
                    return;
                }
                if (beforeDiag === undefined) {
                    diag.disable();
                    return;
                }
                const api = readProperty(globalThis, OTEL_GLOBAL_API_KEY);
                if (Predicate.isObject(api)) {
                    Reflect.set(api, 'diag', beforeDiag);
                }
            };
            if (!owned.some((entry) => entry.slot.countsAsStarted && entry.owned)) {
                yield* shutdownSdk(sdk, () => cleanup(installedDiag === beforeDiag ? undefined : installedDiag), config.shutdownTimeout);
                return { sdk, started: false, cleanup: Function.constVoid };
            }
            diag.setLogger(diagnostics, { logLevel: config.diagLevel(), suppressOverrideMessage: true });
            const activeDiag = readOtelGlobal('diag');
            if (owned.some((entry) => entry.slot.key === 'metrics' && entry.owned) && config.onMetricsStarted !== undefined) {
                yield* config.onMetricsStarted;
            }
            return { sdk, started: true, cleanup: () => cleanup(activeDiag) };
        }),
        ({ sdk, started, cleanup }) => (started ? shutdownSdk(sdk, cleanup, config.shutdownTimeout) : Effect.void),
    );

const registerSdkInstrumentations = Effect.fnUntraced(function* (instrumentations: StartSdkFromEnvOptions['instrumentations']) {
    const flat = instrumentations?.flat() ?? [];
    if (flat.length === 0) {
        return;
    }
    const loaded = yield* loadOptional(() => import('@opentelemetry/instrumentation'), 'OpenTelemetry instrumentation registration unavailable');
    if (Option.isNone(loaded)) {
        return;
    }
    yield* Effect.acquireRelease(
        Effect.sync(() => loaded.value.registerInstrumentations({ instrumentations: flat })),
        (unregister) => Effect.sync(unregister),
    );
});

const makeTtyMirror = () => {
    const pretty = Logger.consolePrettyTty();
    return Logger.make((entry: Logger.Options<unknown>) => {
        if (LogLevel.isGreaterThanOrEqualTo(entry.logLevel, 'Warn')) {
            pretty.log(entry);
        }
    });
};

const createOtlpMetricExporter = Effect.fnUntraced(function* () {
    const raw = yield* Config.schema(NonEmptyToken, 'OTEL_EXPORTER_OTLP_METRICS_PROTOCOL').pipe(Config.orElse(Function.constant(Config.schema(NonEmptyToken, 'OTEL_EXPORTER_OTLP_PROTOCOL'))), Effect.option);
    const protocol: keyof typeof METRIC_EXPORTERS = Option.isSome(raw) && Schema.is(MetricProtocol)(raw.value) ? raw.value : 'http/protobuf';
    if (Option.isSome(raw) && !Schema.is(MetricProtocol)(raw.value)) {
        yield* Effect.logWarning('OTEL_EXPORTER_OTLP_METRICS_PROTOCOL unrecognized, using http/protobuf').pipe(Effect.annotateLogs({ protocol: raw.value }));
    }
    return yield* Effect.tryPromise({
        try: METRIC_EXPORTERS[protocol],
        catch: (cause) => new Cause.UnknownError(cause, 'OTLP metric exporter failed to initialize'),
    }).pipe(
        Effect.tapError((error) => Effect.logWarning('OTLP metric exporter failed to initialize', Cause.fail(error)).pipe(Effect.annotateLogs({ protocol }))),
        Effect.option,
    );
});

const createPrometheusReader = Effect.fnUntraced(function* (producer: MetricProducer) {
    const [loaded, host, port] = yield* Effect.all(
        [
            loadOptional(() => import('@opentelemetry/exporter-prometheus'), 'Prometheus metric exporter unavailable'),
            Config.schema(Schema.Trim.check(Schema.isNonEmpty()), 'OTEL_EXPORTER_PROMETHEUS_HOST').pipe(Effect.option),
            Config.option(Config.schema(Port, 'OTEL_EXPORTER_PROMETHEUS_PORT')).pipe(
                Effect.tapError((error) => Effect.logWarning('OTEL_EXPORTER_PROMETHEUS_PORT invalid, using default', Cause.fail(error))),
                Effect.orElseSucceed(Option.none<number>),
            ),
        ],
        { concurrency: 'unbounded' },
    );
    if (Option.isNone(loaded)) {
        return Option.none();
    }
    const exporter = new loaded.value.PrometheusExporter({
        ...(Option.isSome(host) ? { host: host.value } : undefined),
        ...(Option.isSome(port) ? { port: port.value } : undefined),
        metricProducers: [producer],
        preventServerStart: true,
    });
    const start = Effect.tryPromise({
        try: () => exporter.startServer(),
        catch: (cause) => new Cause.UnknownError(cause, 'Prometheus exporter server failed to start'),
    }).pipe(Effect.ignore({ log: 'Warn', message: 'Prometheus exporter server failed to start' }));
    return Option.some({ reader: exporter, start });
});

const buildMetricReaders = Effect.fnUntraced(function* (names: readonly string[]) {
    if (Array.isReadonlyArrayEmpty(names)) {
        return { readers: Array.empty<IMetricReader>(), start: Effect.void };
    }
    const hasPrometheus = Array.contains(names, 'prometheus');
    const hasConsole = Array.contains(names, 'console');
    const hasOtlp = Array.contains(names, 'otlp');
    const loaded = yield* loadOptional(() => Promise.all([import('@opentelemetry/sdk-metrics'), import('@effect/opentelemetry/OtelMetrics')]), 'OpenTelemetry metric readers unavailable');
    if (Option.isNone(loaded)) {
        return { readers: Array.empty<IMetricReader>(), start: Effect.void };
    }
    const [{ ConsoleMetricExporter, PeriodicExportingMetricReader }, { makeProducer }] = loaded.value;
    const [interval, timeout] = hasConsole || hasOtlp ? yield* Effect.all([readPositiveInt('OTEL_METRIC_EXPORT_INTERVAL', 60_000), readPositiveInt('OTEL_METRIC_EXPORT_TIMEOUT', 30_000)]) : [60_000, 30_000];
    const timing = { exportIntervalMillis: interval, exportTimeoutMillis: Math.min(timeout, interval) };
    const makeEffectProducer = (preference: TemporalityPreference) => makeProducer(preference).pipe(Effect.provide(layerEmpty));
    const prometheus = hasPrometheus ? yield* createPrometheusReader(yield* makeEffectProducer('cumulative')) : Option.none();
    const consoleReader = hasConsole ? Option.some<IMetricReader>(new PeriodicExportingMetricReader({ exporter: new ConsoleMetricExporter(), metricProducers: [yield* makeEffectProducer('cumulative')], ...timing })) : Option.none();
    const otlpExporter = hasOtlp ? yield* createOtlpMetricExporter() : Option.none<PushMetricExporter>();
    const temporality: TemporalityPreference = Option.isSome(otlpExporter)
        ? yield* Config.schema(NonEmptyToken, 'OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE').pipe(
              Effect.map((value): TemporalityPreference => (value === 'delta' || value === 'lowmemory' ? 'delta' : 'cumulative')),
              Effect.orElseSucceed(Function.constant<TemporalityPreference>('cumulative')),
          )
        : 'cumulative';
    const otlpReader = Option.isSome(otlpExporter) ? Option.some<IMetricReader>(new PeriodicExportingMetricReader({ exporter: otlpExporter.value, metricProducers: [yield* makeEffectProducer(temporality)], ...timing })) : Option.none();
    const readers = [...prometheus.pipe(Option.map(Struct.get('reader')), Option.toArray), ...Option.toArray(consoleReader), ...Option.toArray(otlpReader)];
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
            const { exporter } = reader.periodic;
            const preference = exporter.otlp_http?.temporality_preference ?? exporter.otlp_grpc?.temporality_preference ?? exporter['otlp_file/development']?.temporality_preference ?? exporter.console?.temporality_preference;
            reader.periodic.producers = appendEffectProducer(reader.periodic.producers, { effect: preference === 'delta' || preference === 'low_memory' ? { temporality: 'delta' } : {} });
        }
        if (Predicate.isObject(reader.pull)) {
            reader.pull.producers = appendEffectProducer(reader.pull.producers, { effect: {} });
        }
    }
};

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

const activeSignalsLayer = Effect.fnUntraced(function* (metricsOption: NodeOptions['metrics']) {
    const [sdkTrace, sdkMetrics, sdkLogs] = yield* Effect.all([Effect.promise(() => import('@opentelemetry/sdk-trace')), Effect.promise(() => import('@opentelemetry/sdk-metrics')), Effect.promise(() => import('@opentelemetry/sdk-logs'))], { concurrency: 'unbounded' });
    const hasTraces = unwrapTracerProvider(trace.getTracerProvider()) instanceof sdkTrace.TracerProvider;
    const hasMetrics = metrics.getMeterProvider() instanceof sdkMetrics.MeterProvider;
    const loggerProvider = logs.getLoggerProvider();
    const activeLoggerProvider = loggerProvider instanceof sdkLogs.LoggerProvider ? loggerProvider : undefined;
    const logged = activeLoggerProvider === undefined ? Layer.empty : yield* Effect.promise(() => import('@effect/opentelemetry/OtelLogger')).pipe(Effect.map((otelLogger) => Layer.provide(otelLogger.layer({}), Layer.succeed(otelLogger.OtelLoggerProvider, activeLoggerProvider))));
    const metered = hasMetrics && metricsOption !== false ? NodeMetrics.layer(metricsOption) : Layer.empty;
    return Layer.mergeAll(hasTraces ? layerGlobal : Layer.empty, metered, logged);
});

const startFromConfigFile = Effect.fnUntraced(function* (configFile: string, options: NodeOptions, shutdownTimeout: Duration.Input) {
    const [local, diagLevel, loaded] = yield* Effect.all(
        [Effect.context<never>(), readDiagLevel, loadOptional(() => Promise.all([import('@opentelemetry/sdk-node'), import('@opentelemetry/api-config'), import('@opentelemetry/sdk-config'), import('@effect/opentelemetry/OtelMetrics')]), 'OpenTelemetry SDK packages unavailable for config file')],
        { concurrency: 'unbounded' },
    );
    if (Option.isNone(loaded)) {
        return Layer.empty;
    }
    const [{ startNodeSdk }, { config: otelConfig }, { mergeResourceAttributesConfig }, { makeProducer }] = loaded.value;
    const inspected: { customized: boolean; disabled: boolean; logLevel: DeclarativeConfig['log_level'] } = { customized: false, disabled: false, logLevel: undefined };
    const componentProviderRegistries: NonNullable<StartSdkFromConfigOptions['componentProviderRegistries']> = [
        {
            MetricProducer: {
                effect: (_reg, props) => Effect.runSyncWith(local)(makeProducer(props['temporality'] === 'delta' ? 'delta' : 'cumulative').pipe(Effect.provide(layerEmpty))),
            },
        },
    ];
    const customizeConfig = (config: DeclarativeConfig) => {
        const disabled = config.disabled === true;
        inspected.customized = true;
        inspected.disabled = disabled;
        inspected.logLevel = config.log_level;
        if (disabled) {
            return;
        }
        attachEffectProducers(config.meter_provider);
        const existing = new Set((mergeResourceAttributesConfig(config.resource?.attributes ?? undefined, config.resource?.attributes_list) ?? []).filter(({ value }) => value !== null).map(Struct.get('name')));
        const candidates: Record.ReadonlyRecord<string, unknown> = {
            ...options.resource.attributes,
            [ATTR_SERVICE_NAME]: options.resource.serviceName,
            ...(options.resource.serviceVersion === undefined || options.resource.serviceVersion === '' ? undefined : { [ATTR_SERVICE_VERSION]: options.resource.serviceVersion }),
        };
        const desired = Record.filterMap(candidates, (raw, name) => (existing.has(name) ? Result.failVoid : Result.mapError(Schema.decodeUnknownResult(ConfigAttributeValue)(globalThis.Array.isArray(raw) ? raw.filter(Predicate.isNotNullish) : raw), Function.constVoid)));
        const additions = Record.collect(desired, (name, value) => ({ name, value }));
        if (additions.length > 0) {
            Object.assign(config, { resource: { ...config.resource, attributes: [...(config.resource?.attributes ?? []), ...additions] } });
        }
    };
    const acquired = yield* acquireSdk({
        otelConfig,
        start: () => startNodeSdk({ componentProviderRegistries, customizeConfig }),
        diagLevel: () => {
            if (Predicate.isNullish(inspected.logLevel)) {
                return diagLevel;
            }
            const base = inspected.logLevel.replace(/[2-4]$/u, '');
            if (base === 'trace') {
                return inspected.logLevel === 'trace' ? DiagLogLevel.ALL : DiagLogLevel.VERBOSE;
            }
            return base === 'fatal' ? DiagLogLevel.NONE : (diagLogLevelFromString(base) ?? diagLevel);
        },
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
    return yield* activeSignalsLayer(options.metrics);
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
    const [diagLevel, loaded] = yield* Effect.all([readDiagLevel, loadOptional(() => import('@opentelemetry/sdk-node'), 'OpenTelemetry Node SDK unavailable')], { concurrency: 'unbounded' });
    if (Option.isNone(loaded)) {
        return Layer.empty;
    }
    const { startNodeSdk } = loaded.value;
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
        diagLevel: Function.constant(effectiveDiagLevel),
        onMetricsStarted: builtMetrics.start,
        shutdownTimeout,
    });
    if (!acquired.started) {
        yield* Effect.forEach(builtMetrics.readers, (reader) => shutdownSdk(reader, Function.constVoid, shutdownTimeout), { concurrency: 'unbounded', discard: true });
        return Layer.empty;
    }
    yield* registerSdkInstrumentations(instrumentations);
    return yield* activeSignalsLayer(options.metrics);
});

const nodeSdkLayer = Effect.fnUntraced(function* (options: NodeOptions) {
    const shutdownTimeout = options.shutdownTimeout ?? Duration.seconds(3);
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
    const write = Option.isSome(service) ? yield* Effect.option(service.value.open(serviceName).pipe(Effect.tapError((error) => Effect.logWarning('system log unavailable', Cause.fail(error))))) : Option.none();
    if (Option.isNone(write)) {
        return LogFilter.layer({ level, scopes: filter });
    }
    const systemLogger = Logger.make((entry: Logger.Options<unknown>) => {
        if (entry.logLevel !== 'All' && entry.logLevel !== 'None') {
            const formatted = record.log(entry);
            write.value(formatted.scope ?? serviceName, entry.logLevel, () => LogRecord.formatText(formatted));
        }
    });
    return Layer.merge(Logger.layer([systemLogger], { mergeWithExisting: true }), Layer.succeed(References.MinimumLogLevel, 'Trace')).pipe(Layer.provideMerge(LogFilter.layer({ level, scopes: filter, enforceFloor: true })));
}, Layer.unwrap);

const layer = (options: NodeOptions): Layer.Layer<never> => {
    const { resource, file } = options;
    const level = options.level ?? References.MinimumLogLevel.defaultValue();
    const filter = options.filter ?? {};
    const record = LogRecord.make({ ...resource, attributes: { [ATTR_PROCESS_PID]: process.pid, ...resource.attributes } });
    const json = Logger.map(record, Formatter.formatJson);
    const sinks: readonly Sink[] = options.sinks ?? (file === undefined ? [Logger.withConsoleError(json)] : [RotatingFile.toLogger(json, file.path, file.rotation), ...(process.stderr.isTTY ? [makeTtyMirror()] : [])]);
    return processHooksLayer(file?.path).pipe(Layer.provideMerge(systemAndFilterLayer(record, resource.serviceName, level, filter)), Layer.provideMerge(nodeSdkLayer(options)), Layer.provideMerge([LogRecord.layer(sinks), Layer.succeed(Logger.LogToStderr, true), envContextLayer]));
};

const layerFromConfig = Effect.fnUntraced(function* (
    options: Omit<NodeOptions, 'file'> & {
        readonly target: 'file' | 'stderr';
        readonly file?: string | undefined;
        readonly rotation?: Parameters<typeof RotatingFile.toLogger>[2] | undefined;
    },
): Effect.fn.Return<Layer.Layer<never>> {
    const { resource, target, level, filter, file, rotation, ...rest } = options;
    const results = yield* Effect.all(
        {
            level: readLogSetting('level', Config.schema(LogFilter.Level)),
            filter: readLogSetting('filter', Config.schema(LogFilter.Scopes)),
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
    const resolvedRotation = {
        ...rotation,
        ...(Option.isSome(sizeOption) ? { size: sizeOption.value } : undefined),
        ...(Option.isSome(ageOption) ? { age: ageOption.value } : undefined),
        ...(Option.isSome(backupsOption) ? { backups: backupsOption.value } : undefined),
    };
    const resolvedTarget = results.target.pipe(readOption, Option.getOrElse(Function.constant(target)));
    const resolvedFile = resolvedTarget === 'stderr' ? undefined : { path: file ?? join(yield* resolveLogDirectory(resource.serviceName), `${resource.serviceName}.log`), rotation: resolvedRotation };
    const base = layer({
        ...rest,
        resource,
        level: level ?? results.level.pipe(readOption, Option.getOrElse(References.MinimumLogLevel.defaultValue)),
        filter: { ...filter, ...results.filter.pipe(readOption, Option.getOrElse(Record.empty<string, LogLevel.LogLevel>)) },
        ...(resolvedFile === undefined ? undefined : { file: resolvedFile }),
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

const NodeTelemetry = { layer, layerFromConfig, teardown } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { NodeTelemetry };
