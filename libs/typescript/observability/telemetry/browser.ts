import { layer as otelLoggerLayer, OtelLoggerProvider } from '@effect/opentelemetry/OtelLogger';
import { layer as otelMetricsLayer, type TemporalityPreference } from '@effect/opentelemetry/OtelMetrics';
import { layerTracer as otelTracerLayerTracer, layerWithoutOtelTracer as otelTracerLayerWithout, OtelTracerProvider } from '@effect/opentelemetry/OtelTracer';
import { configToAttributes, layer as otelResourceLayer } from '@effect/opentelemetry/Resource';
import { type Attributes, context, logs, propagation, type TextMapPropagator, type TracerProvider, trace } from '@opentelemetry/api';
import type { Instrumentation, InstrumentationDeps } from '@opentelemetry/browser-api';
import type { ConsoleInstrumentationConfig } from '@opentelemetry/browser-instrumentation/experimental/console';
import type { DocumentLoadInstrumentationConfig } from '@opentelemetry/browser-instrumentation/experimental/document-load';
import type { ElementTimingInstrumentationConfig } from '@opentelemetry/browser-instrumentation/experimental/element-timing';
import type { ErrorsInstrumentationConfig } from '@opentelemetry/browser-instrumentation/experimental/errors';
import type { FetchInstrumentationConfig } from '@opentelemetry/browser-instrumentation/experimental/fetch';
import type { LongAnimationFrameInstrumentationConfig } from '@opentelemetry/browser-instrumentation/experimental/long-animation-frame';
import type { NavigationInstrumentationConfig } from '@opentelemetry/browser-instrumentation/experimental/navigation';
import type { NavigationTimingInstrumentationConfig } from '@opentelemetry/browser-instrumentation/experimental/navigation-timing';
import type { ResourceTimingInstrumentationConfig } from '@opentelemetry/browser-instrumentation/experimental/resource-timing';
import type { UserActionInstrumentationConfig } from '@opentelemetry/browser-instrumentation/experimental/user-action';
import type { WebVitalsInstrumentationConfig } from '@opentelemetry/browser-instrumentation/experimental/web-vitals';
import type { XhrInstrumentationConfig } from '@opentelemetry/browser-instrumentation/experimental/xhr';
import type { LogsConfig, RootConfig, TracesConfig } from '@opentelemetry/browser-sdk';
import type { LocationDocumentProviderConfig } from '@opentelemetry/browser-sdk/document';
import type { LogsSdk } from '@opentelemetry/browser-sdk/logs';
import type { SessionIdGenerator, SessionProvider, SessionStore } from '@opentelemetry/browser-sdk/session';
import type { TracesSdk } from '@opentelemetry/browser-sdk/traces';
import type { LogRecordProcessor } from '@opentelemetry/sdk-logs';
import type { SpanProcessor } from '@opentelemetry/sdk-trace';
import { Array, Cause, Context, Duration, Effect, Function, Layer, Logger, type LogLevel, Metric, MutableRef, Option, Predicate, Record, References, Result, type Scope, Semaphore, Struct } from 'effect';
import { LogFilter } from '#/log-filter';
import { LogRecord } from '#/log-record';

// --- [TYPES] ---------------------------------------------------------------------------

interface InstrumentConfigMap {
    readonly webVitals: WebVitalsInstrumentationConfig;
    readonly errors: ErrorsInstrumentationConfig;
    readonly fetch: FetchInstrumentationConfig;
    readonly xhr: XhrInstrumentationConfig;
    readonly documentLoad: DocumentLoadInstrumentationConfig;
    readonly navigation: NavigationInstrumentationConfig;
    readonly navigationTiming: NavigationTimingInstrumentationConfig;
    readonly resourceTiming: ResourceTimingInstrumentationConfig;
    readonly elementTiming: ElementTimingInstrumentationConfig;
    readonly userAction: UserActionInstrumentationConfig;
    readonly longAnimationFrame: LongAnimationFrameInstrumentationConfig;
    readonly console: ConsoleInstrumentationConfig;
}

type InstrumentConfigs = {
    readonly [K in keyof InstrumentConfigMap]?: boolean | InstrumentConfigMap[K] | undefined;
};

type InstrumentTable = {
    readonly [K in keyof InstrumentConfigMap]: {
        readonly signal: 'logs' | 'traces';
        readonly defaultEnabled?: true;
        readonly load: (config: InstrumentConfigMap[K] | undefined, selfUrls: readonly string[]) => Promise<Instrumentation>;
    };
};

interface LoadedInstrumentation {
    readonly signal: 'logs' | 'traces';
    readonly instance: Instrumentation;
}

type LifecycleState = 'disabled' | 'starting' | 'enabled' | 'closed';

interface SessionOptions {
    readonly maxDuration?: Duration.Input | undefined;
    readonly inactivityTimeout?: Duration.Input | undefined;
    readonly store?: SessionStore | undefined;
    readonly idGenerator?: SessionIdGenerator | undefined;
}

interface SignalSdkOptions {
    readonly url?: string | undefined;
    readonly headers?: Record.ReadonlyRecord<string, string> | undefined;
    readonly batchProcessor?: RootConfig['batchProcessorConfig'];
}

interface LogsOptions extends SignalSdkOptions {
    readonly processors?: readonly LogRecordProcessor[] | undefined;
    readonly limits?: LogsConfig['logRecordLimits'];
}

interface TracesOptions extends SignalSdkOptions {
    readonly processors?: readonly SpanProcessor[] | undefined;
    readonly sampler?: TracesConfig['sampler'];
    readonly propagators?: readonly TextMapPropagator[] | undefined;
    readonly contextManager?: TracesConfig['contextManager'];
    readonly limits?: TracesConfig['spanLimits'];
}

interface MetricsOptions {
    readonly url?: string | undefined;
    readonly headers?: Record.ReadonlyRecord<string, string> | undefined;
    readonly interval?: Duration.Input | undefined;
    readonly timeout?: Duration.Input | undefined;
    readonly temporality?: TemporalityPreference | undefined;
    readonly runtime?: boolean | undefined;
}

interface BrowserOptions {
    readonly resource: Parameters<typeof configToAttributes>[0];
    readonly baseUrl?: string | undefined;
    readonly headers?: Record.ReadonlyRecord<string, string> | undefined;
    readonly enabled?: boolean | undefined;
    readonly setGlobals?: boolean | undefined;
    readonly logLevel?: RootConfig['logLevel'];
    readonly batchProcessor?: RootConfig['batchProcessorConfig'];
    readonly logs?: false | LogsOptions | undefined;
    readonly traces?: false | TracesOptions | undefined;
    readonly metrics?: false | MetricsOptions | undefined;
    readonly session?: false | SessionOptions | undefined;
    readonly document?: false | LocationDocumentProviderConfig | undefined;
    readonly instrumentations?: false | InstrumentConfigs | undefined;
    readonly extraInstrumentations?: readonly Instrumentation[] | undefined;
    readonly level?: LogLevel.LogLevel | undefined;
    readonly filter?: Record.ReadonlyRecord<string, LogLevel.LogLevel> | undefined;
    readonly sinks?: readonly (Logger.Logger<unknown, unknown> | Effect.Effect<Logger.Logger<unknown, unknown>, never, Scope.Scope>)[] | undefined;
    readonly flushTimeout?: Duration.Input | undefined;
    readonly shutdownTimeout?: Duration.Input | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_FLUSH_TIMEOUT = Duration.seconds(2);
const DEFAULT_SHUTDOWN_TIMEOUT = Duration.seconds(3);
const NOOP_CONTROL = {
    enable: Effect.void,
    disable: Effect.void,
    flush: Effect.void,
    sessionId: Effect.succeedNone,
};

// --- [SERVICES] ------------------------------------------------------------------------

class BrowserTelemetry extends Context.Service<
    BrowserTelemetry,
    {
        readonly enable: Effect.Effect<void>;
        readonly disable: Effect.Effect<void>;
        readonly flush: Effect.Effect<void>;
        readonly sessionId: Effect.Effect<Option.Option<string>>;
    }
>()('@rasm/telemetry/browser/BrowserTelemetry') {
    static readonly layer = (options: BrowserOptions): Layer.Layer<BrowserTelemetry> => {
        const sinks = LogRecord.layer(options.sinks ?? [Logger.consolePrettyBrowser()]);
        const telemetry = Layer.provideMerge(buildBrowserSdkLayer(options), sinks);
        return options.level === undefined && (options.filter === undefined || Record.isEmptyRecord(options.filter)) ? telemetry : Layer.provideMerge(LogFilter.layer(options.level ?? References.MinimumLogLevel.defaultValue(), options.filter ?? {}), telemetry);
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isBrowserRuntime = () => typeof window !== 'undefined' && typeof document !== 'undefined' && typeof navigator !== 'undefined' && typeof window.addEventListener === 'function' && typeof document.addEventListener === 'function';

const hasDelegate = (provider: TracerProvider): provider is TracerProvider & { readonly getDelegate: () => TracerProvider } => Predicate.hasProperty(provider, 'getDelegate') && Predicate.isFunction(provider.getDelegate);

const unwrapTracerProvider = (provider: TracerProvider) => (hasDelegate(provider) ? provider.getDelegate() : provider);

const mergeIgnoreUrls = (selfUrls: readonly string[], ignoreUrls: readonly (string | RegExp)[] | undefined) => (Array.isReadonlyArrayEmpty(selfUrls) && ignoreUrls === undefined ? undefined : [...selfUrls, ...(ignoreUrls ?? [])]);

const mergeHeaders = (base: Record.ReadonlyRecord<string, string> | undefined, override: Record.ReadonlyRecord<string, string> | undefined): Record<string, string> | undefined => (base === undefined && override === undefined ? undefined : { ...base, ...override });

const toPositiveDuration = (input: Duration.Input | undefined, convert: (duration: Duration.Duration) => number): number | undefined =>
    input === undefined
        ? undefined
        : Duration.fromInput(input).pipe(
              Option.map(convert),
              Option.filter((value) => Number.isFinite(value) && value > 0),
              Option.getOrUndefined,
          );

const parseHttpUrl = (raw: string): Option.Option<URL> => {
    const trimmed = raw.trim();
    if (trimmed === '') {
        return Option.none();
    }
    const base = document.baseURI || (typeof location === 'undefined' ? undefined : location.href);
    return Option.liftThrowable(() => new URL(trimmed, base))().pipe(Option.filter((url) => url.protocol === 'http:' || url.protocol === 'https:'));
};

const resolveSignalUrl = Effect.fnUntraced(function* (signal: 'logs' | 'traces' | 'metrics', config: false | { readonly url?: string | undefined } | undefined, base: Option.Option<URL>) {
    if (config === false) {
        return Option.none<string>();
    }
    if (config?.url === undefined) {
        return Option.map(base, (url) => `${url.origin}${url.pathname.replace(/\/+$/u, '')}/v1/${signal}${url.search}`);
    }
    const parsed = parseHttpUrl(config.url);
    if (Option.isNone(parsed)) {
        yield* Effect.logWarning('invalid browser OTLP signal url').pipe(Effect.annotateLogs({ signal, url: config.url }));
        return Option.none<string>();
    }
    const { origin, pathname, search } = parsed.value;
    return Option.some(`${origin}${pathname}${search}`);
});

const hasSignalProcessors = (config: false | { readonly processors?: readonly unknown[] | undefined } | undefined) => config !== false && (config?.processors?.length ?? 0) > 0;

const resolveSignalPlan = Effect.fnUntraced(function* (options: BrowserOptions) {
    const parsedBase = options.baseUrl === undefined ? Option.none<URL>() : parseHttpUrl(options.baseUrl);
    if (options.baseUrl !== undefined && Option.isNone(parsedBase)) {
        yield* Effect.logWarning('invalid browser OTLP baseUrl').pipe(Effect.annotateLogs({ baseUrl: options.baseUrl }));
    }
    const [logsUrl, tracesUrl, metricsUrl] = yield* Effect.all([resolveSignalUrl('logs', options.logs, parsedBase), resolveSignalUrl('traces', options.traces, parsedBase), resolveSignalUrl('metrics', options.metrics, parsedBase)]);
    const logsActive = Option.isSome(logsUrl) || hasSignalProcessors(options.logs);
    const tracesActive = Option.isSome(tracesUrl) || hasSignalProcessors(options.traces);
    const metricsActive = Option.isSome(metricsUrl);
    if (!logsActive && !tracesActive && !metricsActive) {
        return Option.none();
    }
    return Option.some({
        logsUrl,
        tracesUrl,
        metricsUrl,
        logsActive,
        tracesActive,
        selfUrls: Array.dedupe([...Option.toArray(logsUrl), ...Option.toArray(tracesUrl), ...Option.toArray(metricsUrl)]),
    });
});

const buildSignalSdkConfig = (options: BrowserOptions, signal: SignalSdkOptions | undefined, url: Option.Option<string>, resourceAttributes: Attributes): Omit<RootConfig, 'enabled' | 'instrumentations'> => {
    const headers = mergeHeaders(options.headers, signal?.headers);
    const batchProcessor = signal?.batchProcessor ?? options.batchProcessor;
    return {
        serviceName: options.resource.serviceName,
        ...(options.resource.serviceVersion === undefined ? undefined : { serviceVersion: options.resource.serviceVersion }),
        resourceAttributes: { ...resourceAttributes },
        ...(options.setGlobals === undefined ? undefined : { setGlobals: options.setGlobals }),
        ...(options.logLevel === undefined ? undefined : { logLevel: options.logLevel }),
        ...(batchProcessor === undefined ? undefined : { batchProcessorConfig: batchProcessor }),
        ...(Option.isNone(url) ? undefined : { exportConfig: { url: url.value, ...(headers === undefined ? undefined : { headers }) } }),
    };
};

const loadInstrumentTask = <K extends keyof InstrumentConfigMap>(key: K, configs: InstrumentConfigs | undefined, activeSignals: { readonly logs: boolean; readonly traces: boolean }, selfUrls: readonly string[]): Result.Result<Effect.Effect<LoadedInstrumentation>, void> => {
    const entry = INSTRUMENTS[key];
    if (!activeSignals[entry.signal]) {
        return Result.failVoid;
    }
    const config: boolean | InstrumentConfigMap[K] | undefined = configs?.[key];
    if (config === false || (config === undefined && entry.defaultEnabled !== true)) {
        return Result.failVoid;
    }
    return Result.succeed(Effect.promise(() => entry.load(config === true ? undefined : config, selfUrls)).pipe(Effect.map((instance) => ({ signal: entry.signal, instance }))));
};

const loadInstrumentations = (configs: false | InstrumentConfigs | undefined, activeSignals: { readonly logs: boolean; readonly traces: boolean }, selfUrls: readonly string[]) => {
    if (configs === false || (!activeSignals.logs && !activeSignals.traces)) {
        return Effect.succeed(Array.empty<LoadedInstrumentation>());
    }
    const tasks = Array.filterMap(Struct.keys(INSTRUMENTS), (key) => loadInstrumentTask(key, configs, activeSignals, selfUrls));
    return Effect.all(tasks, { concurrency: 'unbounded' });
};

const startSessionManager = (manager: { readonly start: () => Promise<void>; readonly shutdown: () => void }, state: MutableRef.MutableRef<LifecycleState>) => () =>
    manager.start().finally(() => {
        const current = MutableRef.get(state);
        if (current !== 'starting' && current !== 'enabled') {
            manager.shutdown();
        }
    });

const buildSession = Effect.fnUntraced(function* (config: false | SessionOptions | undefined, state: MutableRef.MutableRef<LifecycleState>, startTimeout: Duration.Input) {
    if (config === false) {
        return {
            start: Effect.void,
            stop: Effect.void,
            sessionId: Effect.succeedNone,
            logProcessors: Array.empty<LogRecordProcessor>(),
            spanProcessors: Array.empty<SpanProcessor>(),
        };
    }
    const { createDefaultSessionIdGenerator, createLocalStorageSessionStore, createSessionLogRecordProcessor, createSessionManager, createSessionSpanProcessor } = yield* Effect.promise(() => import('@opentelemetry/browser-sdk/session'));
    const maxDuration = toPositiveDuration(config?.maxDuration, Duration.toSeconds);
    const inactivityTimeout = toPositiveDuration(config?.inactivityTimeout, Duration.toSeconds);
    const manager = createSessionManager({
        sessionIdGenerator: config?.idGenerator ?? createDefaultSessionIdGenerator(),
        sessionStore: config?.store ?? createLocalStorageSessionStore(),
        ...(maxDuration === undefined ? undefined : { maxDuration }),
        ...(inactivityTimeout === undefined ? undefined : { inactivityTimeout }),
    });
    const provider: SessionProvider = {
        getSessionId: () => (MutableRef.get(state) === 'enabled' ? manager.getSessionId() : null),
    };
    return {
        start: Effect.tryPromise({
            try: startSessionManager(manager, state),
            catch: (cause) => new Cause.UnknownError(cause, 'browser session manager start failed'),
        }).pipe(Effect.ignore({ log: 'Warn', message: 'browser session manager start failed' }), Effect.interruptible, Effect.timeoutOption(startTimeout), Effect.asVoid),
        stop: Effect.sync(() => {
            manager.shutdown();
        }),
        sessionId: Effect.sync(() => Option.fromNullishOr(provider.getSessionId())),
        logProcessors: [createSessionLogRecordProcessor(provider)],
        spanProcessors: [createSessionSpanProcessor(provider)],
    };
});

const buildDocument = Effect.fnUntraced(function* (config: false | LocationDocumentProviderConfig | undefined) {
    if (config === false) {
        return {
            logProcessors: Array.empty<LogRecordProcessor>(),
            spanProcessors: Array.empty<SpanProcessor>(),
        };
    }
    const { createDocumentLogRecordProcessor, createDocumentSpanProcessor, createLocationDocumentProvider } = yield* Effect.promise(() => import('@opentelemetry/browser-sdk/document'));
    const provider = createLocationDocumentProvider(config);
    return {
        logProcessors: [createDocumentLogRecordProcessor(provider)],
        spanProcessors: [createDocumentSpanProcessor(provider)],
    };
});

const shutdownSdk = (sdk: { readonly invalidConfig?: boolean; readonly shutdown: () => Promise<void> }, timeout: Duration.Input, message: string, cleanup: () => void) =>
    sdk.invalidConfig === true
        ? Effect.void
        : Effect.tryPromise({
              try: () => sdk.shutdown(),
              catch: (cause) => new Cause.UnknownError(cause, message),
          }).pipe(Effect.ignore({ log: 'Warn', message }), Effect.interruptible, Effect.timeoutOption(timeout), Effect.asVoid, Effect.ensuring(Effect.sync(cleanup)));

const shutdownLogsSdk = (sdk: LogsSdk, ownsGlobals: boolean, timeout: Duration.Input) =>
    shutdownSdk(sdk, timeout, 'browser logs telemetry shutdown failed', () => {
        if (ownsGlobals && sdk.loggerProvider !== undefined && logs.getLoggerProvider() === sdk.loggerProvider) {
            logs.disable();
        }
    });

const shutdownTracesSdk = (sdk: TracesSdk, ownsGlobals: boolean, timeout: Duration.Input) =>
    shutdownSdk(sdk, timeout, 'browser traces telemetry shutdown failed', () => {
        if (ownsGlobals && sdk.tracerProvider !== undefined && unwrapTracerProvider(trace.getTracerProvider()) === sdk.tracerProvider) {
            trace.disable();
            propagation.disable();
            context.disable();
        }
    });

const forceFlush = (target: { readonly forceFlush: () => Promise<void> }) =>
    Effect.tryPromise({
        try: () => target.forceFlush(),
        catch: (cause) => new Cause.UnknownError(cause, 'browser telemetry flush failed'),
    }).pipe(Effect.ignore);

const acquireLogsSdk = Effect.fnUntraced(function* (options: BrowserOptions, url: Option.Option<string>, resourceAttributes: Attributes, sharedProcessors: readonly LogRecordProcessor[], shutdownTimeout: Duration.Input) {
    const logsConfig = options.logs;
    if (logsConfig === false) {
        return Option.none();
    }
    const userProcessors = logsConfig?.processors ?? [];
    if (Option.isNone(url) && userProcessors.length === 0) {
        return Option.none();
    }
    const [{ startLogsSdk }, sdkLogs] = yield* Effect.all([Effect.promise(() => import('@opentelemetry/browser-sdk/logs')), Effect.promise(() => import('@opentelemetry/sdk-logs'))], { concurrency: 'unbounded' });
    const processors = [...sharedProcessors, ...userProcessors];
    const config: LogsConfig = {
        ...buildSignalSdkConfig(options, logsConfig, url, resourceAttributes),
        ...(processors.length === 0 ? undefined : { processors }),
        ...(logsConfig?.limits === undefined ? undefined : { logRecordLimits: logsConfig.limits }),
    };
    const sdk = yield* Effect.acquireRelease(
        Effect.sync(() => startLogsSdk(config)),
        (started) => shutdownLogsSdk(started, options.setGlobals !== false, shutdownTimeout),
    );
    if (sdk.invalidConfig === true) {
        yield* Effect.logWarning('browser logs SDK configuration invalid, logs export disabled');
        return Option.none();
    }
    return sdk.loggerProvider instanceof sdkLogs.LoggerProvider ? Option.some(sdk.loggerProvider) : Option.none();
});

const acquireTracesSdk = Effect.fnUntraced(function* (options: BrowserOptions, url: Option.Option<string>, resourceAttributes: Attributes, sharedProcessors: readonly SpanProcessor[], shutdownTimeout: Duration.Input) {
    const tracesConfig = options.traces;
    if (tracesConfig === false) {
        return Option.none();
    }
    const userProcessors = tracesConfig?.processors ?? [];
    if (Option.isNone(url) && userProcessors.length === 0) {
        return Option.none();
    }
    const [{ startTracesSdk }, sdkTrace] = yield* Effect.all([Effect.promise(() => import('@opentelemetry/browser-sdk/traces')), Effect.promise(() => import('@opentelemetry/sdk-trace'))], { concurrency: 'unbounded' });
    const processors = [...sharedProcessors, ...userProcessors];
    const config: TracesConfig = {
        ...buildSignalSdkConfig(options, tracesConfig, url, resourceAttributes),
        ...(processors.length === 0 ? undefined : { processors }),
        ...(tracesConfig?.sampler === undefined ? undefined : { sampler: tracesConfig.sampler }),
        ...(tracesConfig?.propagators === undefined ? undefined : { propagators: [...tracesConfig.propagators] }),
        ...(tracesConfig?.contextManager === undefined ? undefined : { contextManager: tracesConfig.contextManager }),
        ...(tracesConfig?.limits === undefined ? undefined : { spanLimits: tracesConfig.limits }),
    };
    const sdk = yield* Effect.acquireRelease(
        Effect.sync(() => startTracesSdk(config)),
        (started) => shutdownTracesSdk(started, options.setGlobals !== false, shutdownTimeout),
    );
    if (sdk.invalidConfig === true) {
        yield* Effect.logWarning('browser traces SDK configuration invalid, traces export disabled');
        return Option.none();
    }
    return sdk.tracerProvider instanceof sdkTrace.TracerProvider ? Option.some({ provider: sdk.tracerProvider, propagator: sdk.propagator }) : Option.none();
});

const acquireMetrics = Effect.fnUntraced(function* (config: false | MetricsOptions | undefined, url: Option.Option<string>, baseHeaders: Record.ReadonlyRecord<string, string> | undefined, resource: Parameters<typeof otelResourceLayer>[0], shutdownTimeout: Duration.Input) {
    if (config === false || Option.isNone(url)) {
        return Option.none();
    }
    const [{ PeriodicExportingMetricReader }, { OTLPMetricExporter }] = yield* Effect.all([Effect.promise(() => import('@opentelemetry/sdk-metrics')), Effect.promise(() => import('@opentelemetry/exporter-metrics-otlp-http'))], { concurrency: 'unbounded' });
    const headers = mergeHeaders(baseHeaders, config?.headers);
    const intervalMs = toPositiveDuration(config?.interval, Duration.toMillis);
    const rawTimeoutMs = toPositiveDuration(config?.timeout, Duration.toMillis);
    const timeoutMs = rawTimeoutMs !== undefined && intervalMs !== undefined ? Math.min(intervalMs, rawTimeoutMs) : rawTimeoutMs;
    const reader = new PeriodicExportingMetricReader({
        exporter: new OTLPMetricExporter({ url: url.value, ...(headers === undefined ? undefined : { headers }) }),
        ...(intervalMs === undefined ? undefined : { exportIntervalMillis: intervalMs }),
        ...(timeoutMs === undefined ? undefined : { exportTimeoutMillis: timeoutMs }),
    });
    const metricsLayer = otelMetricsLayer(Function.constant(reader), {
        shutdownTimeout,
        ...(config?.temporality === undefined ? undefined : { temporality: config.temporality }),
    }).pipe(Layer.provide(otelResourceLayer(resource)));
    return Option.some({
        reader,
        layer: config?.runtime === false ? metricsLayer : Layer.merge(metricsLayer, Metric.enableRuntimeMetricsLayer),
    });
});

const runInstrumentationStep = (instrumentation: Instrumentation, run: (target: Instrumentation) => void, message: string) =>
    Effect.try({
        try: () => {
            run(instrumentation);
        },
        catch: (cause) => new Cause.UnknownError(cause, message),
    }).pipe(Effect.annotateLogs({ instrumentation: instrumentation.instrumentationName }), Effect.ignore({ log: 'Warn', message }));

const runInstrumentations = (instrumentations: readonly Instrumentation[], run: (target: Instrumentation) => void, message: string) => Effect.forEach(instrumentations, (instrumentation) => runInstrumentationStep(instrumentation, run, message), { discard: true });

const disableInstrumentation = (target: Instrumentation) => {
    target.disable();
};

const buildController = (
    state: MutableRef.MutableRef<LifecycleState>,
    instrumentations: readonly Instrumentation[],
    deps: InstrumentationDeps,
    session: { readonly start: Effect.Effect<void>; readonly stop: Effect.Effect<void>; readonly sessionId: Effect.Effect<Option.Option<string>> },
    flushTargets: readonly { readonly forceFlush: () => Promise<void> }[],
    flushTimeout: Duration.Input,
) => {
    const gate = Semaphore.makeUnsafe(1);
    const enableTarget = (target: Instrumentation) => {
        target.enable(deps);
    };
    const enable = gate.withPermit(
        Effect.uninterruptible(
            Effect.gen(function* () {
                if (MutableRef.get(state) !== 'disabled') {
                    return;
                }
                MutableRef.set(state, 'starting');
                yield* session.start;
                MutableRef.set(state, 'enabled');
                yield* runInstrumentations(instrumentations, enableTarget, 'browser instrumentation enable failed');
            }),
        ),
    );
    const transitionOff = (next: 'disabled' | 'closed') =>
        gate.withPermit(
            Effect.uninterruptible(
                Effect.gen(function* () {
                    const previous = MutableRef.get(state);
                    if (previous === 'closed') {
                        return;
                    }
                    MutableRef.set(state, next);
                    if (previous === 'enabled') {
                        yield* runInstrumentations(instrumentations, disableInstrumentation, 'browser instrumentation disable failed');
                        yield* session.stop;
                    }
                }),
            ),
        );
    const disable = transitionOff('disabled');
    const close = transitionOff('closed');
    const flush = Effect.forEach(flushTargets, forceFlush, { concurrency: 'unbounded', discard: true }).pipe(Effect.timeoutOption(flushTimeout), Effect.when(Effect.sync(() => MutableRef.get(state) !== 'closed')), Effect.asVoid);
    return {
        close,
        service: { enable, disable, flush, sessionId: session.sessionId },
    };
};

const registerUnloadFlush = Effect.fnUntraced(function* (flush: Effect.Effect<void>) {
    const services = yield* Effect.context<never>();
    const signal = yield* Effect.abortSignal;
    const runFlush = Effect.runForkWith(services);
    const onPageHide = () => {
        runFlush(flush);
    };
    const onVisibilityChange = () => {
        if (document.visibilityState === 'hidden') {
            runFlush(flush);
        }
    };
    yield* Effect.sync(() => {
        document.addEventListener('visibilitychange', onVisibilityChange, { signal });
        window.addEventListener('pagehide', onPageHide, { signal });
    });
});

// --- [TABLES] --------------------------------------------------------------------------

const INSTRUMENTS: InstrumentTable = {
    webVitals: {
        signal: 'logs',
        defaultEnabled: true,
        load: (config) => import('@opentelemetry/browser-instrumentation/experimental/web-vitals').then(({ WebVitalsInstrumentation }) => new WebVitalsInstrumentation(config)),
    },
    errors: {
        signal: 'logs',
        defaultEnabled: true,
        load: (config) => import('@opentelemetry/browser-instrumentation/experimental/errors').then(({ ErrorsInstrumentation }) => new ErrorsInstrumentation(config)),
    },
    fetch: {
        signal: 'traces',
        defaultEnabled: true,
        load: (config, selfUrls) => {
            const ignoreUrls = mergeIgnoreUrls(selfUrls, config?.ignoreUrls);
            return import('@opentelemetry/browser-instrumentation/experimental/fetch').then(({ FetchInstrumentation }) => new FetchInstrumentation({ ...config, ...(ignoreUrls === undefined ? undefined : { ignoreUrls }) }));
        },
    },
    xhr: {
        signal: 'traces',
        load: (config, selfUrls) => {
            const ignoreUrls = mergeIgnoreUrls(selfUrls, config?.ignoreUrls);
            return import('@opentelemetry/browser-instrumentation/experimental/xhr').then(({ XhrInstrumentation }) => new XhrInstrumentation({ ...config, ...(ignoreUrls === undefined ? undefined : { ignoreUrls }) }));
        },
    },
    documentLoad: {
        signal: 'traces',
        defaultEnabled: true,
        load: (config) => import('@opentelemetry/browser-instrumentation/experimental/document-load').then(({ DocumentLoadInstrumentation }) => new DocumentLoadInstrumentation(config)),
    },
    navigation: {
        signal: 'logs',
        defaultEnabled: true,
        load: (config) => import('@opentelemetry/browser-instrumentation/experimental/navigation').then(({ NavigationInstrumentation }) => new NavigationInstrumentation(config)),
    },
    navigationTiming: {
        signal: 'logs',
        load: (config) => import('@opentelemetry/browser-instrumentation/experimental/navigation-timing').then(({ NavigationTimingInstrumentation }) => new NavigationTimingInstrumentation(config)),
    },
    resourceTiming: {
        signal: 'logs',
        load: (config, selfUrls) => {
            const ignoreUrls = mergeIgnoreUrls(selfUrls, config?.ignoreUrls);
            return import('@opentelemetry/browser-instrumentation/experimental/resource-timing').then(({ ResourceTimingInstrumentation }) => new ResourceTimingInstrumentation({ ...config, ...(ignoreUrls === undefined ? undefined : { ignoreUrls }) }));
        },
    },
    elementTiming: {
        signal: 'logs',
        load: (config) => import('@opentelemetry/browser-instrumentation/experimental/element-timing').then(({ ElementTimingInstrumentation }) => new ElementTimingInstrumentation(config)),
    },
    userAction: {
        signal: 'logs',
        load: (config) => import('@opentelemetry/browser-instrumentation/experimental/user-action').then(({ UserActionInstrumentation }) => new UserActionInstrumentation(config)),
    },
    longAnimationFrame: {
        signal: 'logs',
        load: (config) => import('@opentelemetry/browser-instrumentation/experimental/long-animation-frame').then(({ LongAnimationFrameInstrumentation }) => new LongAnimationFrameInstrumentation(config)),
    },
    console: {
        signal: 'logs',
        load: (config) => import('@opentelemetry/browser-instrumentation/experimental/console').then(({ ConsoleInstrumentation }) => new ConsoleInstrumentation(config)),
    },
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const buildBrowserSdkLayer = Effect.fnUntraced(function* (options: BrowserOptions): Effect.fn.Return<Layer.Layer<BrowserTelemetry>, never, Scope.Scope> {
    if (!isBrowserRuntime()) {
        return Layer.succeed(BrowserTelemetry, NOOP_CONTROL);
    }
    const plan = yield* resolveSignalPlan(options);
    if (Option.isNone(plan)) {
        return Layer.succeed(BrowserTelemetry, NOOP_CONTROL);
    }
    const { logsUrl, tracesUrl, metricsUrl, logsActive, tracesActive, selfUrls } = plan.value;
    const hasEventSignals = logsActive || tracesActive;
    const state = MutableRef.make<LifecycleState>('disabled');
    const flushTimeout = options.flushTimeout ?? DEFAULT_FLUSH_TIMEOUT;
    const shutdownTimeout = options.shutdownTimeout ?? DEFAULT_SHUTDOWN_TIMEOUT;
    const sessionConfig = !hasEventSignals && options.session === undefined ? false : options.session;
    const [{ browserDetector }, session, doc, instrumentations] = yield* Effect.all(
        [Effect.promise(() => import('@opentelemetry/browser-sdk/browser-detector')), buildSession(sessionConfig, state, flushTimeout), buildDocument(hasEventSignals ? options.document : false), loadInstrumentations(options.instrumentations, { logs: logsActive, traces: tracesActive }, selfUrls)],
        { concurrency: 'unbounded' },
    );
    const detected = browserDetector.detect();
    const resource = { ...options.resource, attributes: { ...detected.attributes, ...options.resource.attributes } };
    const resourceAttributes = configToAttributes(resource);
    const [logsSdk, tracesSdk, metrics] = yield* Effect.all(
        [
            acquireLogsSdk(options, logsUrl, resourceAttributes, [...session.logProcessors, ...doc.logProcessors], shutdownTimeout),
            acquireTracesSdk(options, tracesUrl, resourceAttributes, [...session.spanProcessors, ...doc.spanProcessors], shutdownTimeout),
            acquireMetrics(options.metrics, metricsUrl, options.headers, resource, shutdownTimeout),
        ],
        { concurrency: 'unbounded' },
    );
    const activeInstrumentations = [...instrumentations.filter(({ signal }) => (signal === 'logs' ? Option.isSome(logsSdk) : Option.isSome(tracesSdk))).map(Struct.get('instance')), ...(Option.isSome(logsSdk) || Option.isSome(tracesSdk) ? (options.extraInstrumentations ?? []) : [])];
    const deps: InstrumentationDeps = {
        ...(Option.isNone(tracesSdk) ? undefined : { tracerProvider: tracesSdk.value.provider, ...(tracesSdk.value.propagator === undefined ? undefined : { propagator: tracesSdk.value.propagator }) }),
        ...(Option.isNone(logsSdk) ? undefined : { loggerProvider: logsSdk.value }),
    };
    const flushTargets = [...Option.toArray(logsSdk), ...Option.toArray(Option.map(tracesSdk, Struct.get('provider'))), ...Option.toArray(Option.map(metrics, Struct.get('reader')))];
    const controller = buildController(state, activeInstrumentations, deps, session, flushTargets, flushTimeout);
    yield* Effect.addFinalizer(() => controller.close);
    if (options.enabled !== false) {
        yield* controller.service.enable;
    }
    if (flushTargets.length > 0) {
        yield* registerUnloadFlush(controller.service.flush);
    }
    const tracerLayer = Option.match(tracesSdk, {
        onNone: Function.constant(Layer.empty),
        onSome: ({ provider }) => Layer.provide(otelTracerLayerWithout, Layer.provide(otelTracerLayerTracer, Layer.succeed(OtelTracerProvider, provider))),
    });
    const loggerLayer = Option.match(logsSdk, {
        onNone: Function.constant(Layer.empty),
        onSome: (provider) => Layer.provide(otelLoggerLayer({}), Layer.succeed(OtelLoggerProvider, provider)),
    });
    const metricsLayer = Option.match(metrics, {
        onNone: Function.constant(Layer.empty),
        onSome: Struct.get('layer'),
    });
    return Layer.mergeAll(Layer.succeed(BrowserTelemetry, controller.service), tracerLayer, loggerLayer, metricsLayer);
}, Layer.unwrap);

// --- [EXPORTS] -------------------------------------------------------------------------

export { BrowserTelemetry };
