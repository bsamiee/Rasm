import { layer as otelLoggerLayer, OtelLoggerProvider } from '@effect/opentelemetry/OtelLogger';
import { makeProducer, registerProducer, type TemporalityPreference } from '@effect/opentelemetry/OtelMetrics';
import { layerTracer as otelTracerLayerTracer, layerWithoutOtelTracer as otelTracerLayerWithout, OtelTracerProvider } from '@effect/opentelemetry/OtelTracer';
import { configToAttributes, layer as otelResourceLayer } from '@effect/opentelemetry/Resource';
import { type Attributes, context, logs, propagation, type TextMapPropagator, type TracerProvider, trace } from '@opentelemetry/api';
import type { Instrumentation, InstrumentationDeps } from '@opentelemetry/browser-api';
import type { LogsConfig, RootConfig, TracesConfig } from '@opentelemetry/browser-sdk';
import type { LocationDocumentProviderConfig } from '@opentelemetry/browser-sdk/document';
import type { SessionIdGenerator, SessionProvider, SessionStore } from '@opentelemetry/browser-sdk/session';
import type { LogRecordProcessor } from '@opentelemetry/sdk-logs';
import type { SpanProcessor } from '@opentelemetry/sdk-trace';
import { Array, Cause, Context, Duration, Effect, Function, Layer, Logger, type LogLevel, Metric, MutableRef, Option, Predicate, type Record, Result, type Scope, Semaphore, Struct } from 'effect';
import { LogFilter } from '#/log-filter';
import { LogRecord } from '#/log-record';

// --- [TYPES] ---------------------------------------------------------------------------

type LifecycleState = 'disabled' | 'starting' | 'enabled' | 'closed';

type InstrumentationConfigs = {
    readonly [K in keyof typeof INSTRUMENTATIONS]?: Parameters<(typeof INSTRUMENTATIONS)[K]['load']>[0];
};

interface BrowserOptions {
    readonly resource: Parameters<typeof configToAttributes>[0];
    readonly baseUrl?: string | undefined;
    readonly headers?: Record.ReadonlyRecord<string, string> | undefined;
    readonly enabled?: boolean | undefined;
    readonly setGlobals?: boolean | undefined;
    readonly logLevel?: RootConfig['logLevel'];
    readonly batchProcessor?: RootConfig['batchProcessorConfig'];
    readonly logs?:
        | false
        | {
              readonly url?: string | undefined;
              readonly headers?: Record.ReadonlyRecord<string, string> | undefined;
              readonly batchProcessor?: RootConfig['batchProcessorConfig'];
              readonly processors?: readonly LogRecordProcessor[] | undefined;
              readonly limits?: LogsConfig['logRecordLimits'];
          }
        | undefined;
    readonly traces?:
        | false
        | {
              readonly url?: string | undefined;
              readonly headers?: Record.ReadonlyRecord<string, string> | undefined;
              readonly batchProcessor?: RootConfig['batchProcessorConfig'];
              readonly processors?: readonly SpanProcessor[] | undefined;
              readonly sampler?: TracesConfig['sampler'];
              readonly propagators?: readonly TextMapPropagator[] | undefined;
              readonly contextManager?: TracesConfig['contextManager'];
              readonly limits?: TracesConfig['spanLimits'];
          }
        | undefined;
    readonly metrics?:
        | false
        | {
              readonly url?: string | undefined;
              readonly headers?: Record.ReadonlyRecord<string, string> | undefined;
              readonly interval?: Duration.Input | undefined;
              readonly timeout?: Duration.Input | undefined;
              readonly temporality?: TemporalityPreference | undefined;
              readonly runtime?: boolean | undefined;
          }
        | undefined;
    readonly session?:
        | false
        | {
              readonly maxDuration?: Duration.Input | undefined;
              readonly inactivityTimeout?: Duration.Input | undefined;
              readonly store?: SessionStore | undefined;
              readonly idGenerator?: SessionIdGenerator | undefined;
          }
        | undefined;
    readonly document?: false | LocationDocumentProviderConfig | undefined;
    readonly instrumentations?: false | InstrumentationConfigs | undefined;
    readonly extraInstrumentations?: readonly Instrumentation[] | undefined;
    readonly level?: LogLevel.LogLevel | undefined;
    readonly filter?: Record.ReadonlyRecord<string, LogLevel.LogLevel> | undefined;
    readonly sinks?: readonly (Logger.Logger<unknown, unknown> | Effect.Effect<Logger.Logger<unknown, unknown>, never, Scope.Scope>)[] | undefined;
    readonly flushTimeout?: Duration.Input | undefined;
    readonly shutdownTimeout?: Duration.Input | undefined;
}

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
    static readonly layer = (options: BrowserOptions): Layer.Layer<BrowserTelemetry> => Layer.provideMerge(LogFilter.layer({ level: options.level, scopes: options.filter }), Layer.provideMerge(buildBrowserSdkLayer(options), LogRecord.layer(options.sinks ?? [Logger.consolePrettyBrowser()])));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SIGNALS]

const hasDelegate = (provider: TracerProvider): provider is TracerProvider & { readonly getDelegate: () => TracerProvider } => Predicate.hasProperty(provider, 'getDelegate') && Predicate.isFunction(provider.getDelegate);

const hasForceFlush = (provider: TracerProvider | undefined): provider is TracerProvider & { readonly forceFlush: () => Promise<void> } => Predicate.isObject(provider) && Predicate.hasProperty(provider, 'forceFlush') && Predicate.isFunction(provider.forceFlush);

const readOtelGlobal = (key: string): unknown => {
    const api: unknown = Object.getOwnPropertyDescriptor(globalThis, Symbol.for('opentelemetry.js.api.1'))?.value;
    return Predicate.isObject(api) ? Object.getOwnPropertyDescriptor(api, key)?.value : undefined;
};

const mergeHeaders = (base: Record.ReadonlyRecord<string, string> | undefined, override: Record.ReadonlyRecord<string, string> | undefined): Record<string, string> | undefined => (base === undefined && override === undefined ? undefined : { ...base, ...override });

const toPositiveDuration = (input: Duration.Input | undefined, convert: (duration: Duration.Duration) => number): number | undefined =>
    Option.fromUndefinedOr(input).pipe(
        Option.flatMap(Duration.fromInput),
        Option.map(convert),
        Option.filter((value) => Number.isFinite(value) && value > 0),
        Option.getOrUndefined,
    );

const parseHttpUrl = (raw: string): Option.Option<URL> => {
    const trimmed = raw.trim();
    if (trimmed === '') {
        return Option.none();
    }
    const base = document.baseURI || (typeof location === 'undefined' ? '' : location.href);
    const parsed = URL.parse(trimmed) ?? (base === '' ? null : URL.parse(trimmed, base));
    return Option.fromNullishOr(parsed).pipe(Option.filter((url) => url.protocol === 'http:' || url.protocol === 'https:'));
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
    return Option.some(`${parsed.value.origin}${parsed.value.pathname}${parsed.value.search}`);
});

const resolveSignals = Effect.fnUntraced(function* (options: BrowserOptions) {
    const parsedBase = options.baseUrl === undefined ? Option.none<URL>() : parseHttpUrl(options.baseUrl);
    if (options.baseUrl !== undefined && Option.isNone(parsedBase)) {
        yield* Effect.logWarning('invalid browser OTLP baseUrl').pipe(Effect.annotateLogs({ baseUrl: options.baseUrl }));
    }
    const [logsUrl, tracesUrl, metricsUrl] = yield* Effect.all([resolveSignalUrl('logs', options.logs, parsedBase), resolveSignalUrl('traces', options.traces, parsedBase), resolveSignalUrl('metrics', options.metrics, parsedBase)]);
    const logsActive = Option.isSome(logsUrl) || (options.logs !== false && (options.logs?.processors?.length ?? 0) > 0);
    const tracesActive = Option.isSome(tracesUrl) || (options.traces !== false && (options.traces?.processors?.length ?? 0) > 0);
    if (!logsActive && !tracesActive && Option.isNone(metricsUrl)) {
        return Option.none();
    }
    const selfUrls = Array.dedupe([...Option.toArray(logsUrl), ...Option.toArray(tracesUrl), ...Option.toArray(metricsUrl)]);
    return Option.some({ logsUrl, tracesUrl, metricsUrl, logsActive, tracesActive, selfUrls });
});

// --- [INSTRUMENTATIONS]

const withIgnoreUrls = <Config extends { ignoreUrls?: (string | RegExp)[] }>(config: Config | undefined, selfUrls: readonly string[]) => (Array.isReadonlyArrayEmpty(selfUrls) ? config : { ...config, ignoreUrls: [...selfUrls, ...(config?.ignoreUrls ?? [])] });

const makeInstrumentation = <Module, Config>(signal: 'logs' | 'traces', defaultEnabled: boolean, load: () => Promise<Module>, pick: (module: Module) => new (config?: Config) => Instrumentation, adapt?: (config: NoInfer<Config> | undefined, selfUrls: readonly string[]) => NoInfer<Config> | undefined) => ({
    signal,
    defaultEnabled,
    load: (config: boolean | Config | undefined, selfUrls: readonly string[]) => {
        const resolved = Predicate.isBoolean(config) ? undefined : config;
        return load().then((module) => new (pick(module))(adapt === undefined ? resolved : adapt(resolved, selfUrls)));
    },
});

const INSTRUMENTATIONS = {
    webVitals: makeInstrumentation('logs', true, () => import('@opentelemetry/browser-instrumentation/experimental/web-vitals'), Struct.get('WebVitalsInstrumentation')),
    errors: makeInstrumentation('logs', true, () => import('@opentelemetry/browser-instrumentation/experimental/errors'), Struct.get('ErrorsInstrumentation')),
    fetch: makeInstrumentation('traces', true, () => import('@opentelemetry/browser-instrumentation/experimental/fetch'), Struct.get('FetchInstrumentation'), withIgnoreUrls),
    xhr: makeInstrumentation('traces', false, () => import('@opentelemetry/browser-instrumentation/experimental/xhr'), Struct.get('XhrInstrumentation'), withIgnoreUrls),
    documentLoad: makeInstrumentation('traces', true, () => import('@opentelemetry/browser-instrumentation/experimental/document-load'), Struct.get('DocumentLoadInstrumentation')),
    navigation: makeInstrumentation('logs', true, () => import('@opentelemetry/browser-instrumentation/experimental/navigation'), Struct.get('NavigationInstrumentation')),
    navigationTiming: makeInstrumentation('logs', false, () => import('@opentelemetry/browser-instrumentation/experimental/navigation-timing'), Struct.get('NavigationTimingInstrumentation')),
    resourceTiming: makeInstrumentation('logs', false, () => import('@opentelemetry/browser-instrumentation/experimental/resource-timing'), Struct.get('ResourceTimingInstrumentation'), withIgnoreUrls),
    elementTiming: makeInstrumentation('logs', false, () => import('@opentelemetry/browser-instrumentation/experimental/element-timing'), Struct.get('ElementTimingInstrumentation')),
    userAction: makeInstrumentation('logs', false, () => import('@opentelemetry/browser-instrumentation/experimental/user-action'), Struct.get('UserActionInstrumentation')),
    longAnimationFrame: makeInstrumentation('logs', false, () => import('@opentelemetry/browser-instrumentation/experimental/long-animation-frame'), Struct.get('LongAnimationFrameInstrumentation')),
    console: makeInstrumentation('logs', false, () => import('@opentelemetry/browser-instrumentation/experimental/console'), Struct.get('ConsoleInstrumentation')),
} as const;

const INSTRUMENTATION_TABLE: {
    readonly [K in keyof typeof INSTRUMENTATIONS]: {
        readonly signal: 'logs' | 'traces';
        readonly defaultEnabled: boolean;
        readonly load: (config: InstrumentationConfigs[K] | undefined, selfUrls: readonly string[]) => Promise<Instrumentation>;
    };
} = INSTRUMENTATIONS;

const loadInstrumentation = <K extends keyof typeof INSTRUMENTATIONS>(key: K, configs: InstrumentationConfigs | undefined, activeSignals: { readonly logs: boolean; readonly traces: boolean }, selfUrls: readonly string[]) => {
    const entry = INSTRUMENTATION_TABLE[key];
    if (!activeSignals[entry.signal]) {
        return Result.failVoid;
    }
    const config = configs?.[key];
    if (config === false || (config === undefined && !entry.defaultEnabled)) {
        return Result.failVoid;
    }
    return Result.succeed(
        Effect.tryPromise({
            try: () => entry.load(config, selfUrls),
            catch: (cause) => new Cause.UnknownError(cause, 'browser instrumentation failed to load'),
        }).pipe(
            Effect.map((instance) => ({ signal: entry.signal, instance })),
            Effect.tapError((error) => Effect.logWarning('browser instrumentation failed to load', Cause.fail(error)).pipe(Effect.annotateLogs({ instrumentation: key }))),
            Effect.option,
        ),
    );
};

const loadInstrumentations = (configs: false | InstrumentationConfigs | undefined, activeSignals: { readonly logs: boolean; readonly traces: boolean }, selfUrls: readonly string[]) =>
    configs === false || (!activeSignals.logs && !activeSignals.traces)
        ? Effect.succeed(Array.empty<{ readonly signal: 'logs' | 'traces'; readonly instance: Instrumentation }>())
        : Effect.all(
              Array.filterMap(Struct.keys(INSTRUMENTATIONS), (key) => loadInstrumentation(key, configs, activeSignals, selfUrls)),
              { concurrency: 'unbounded' },
          ).pipe(Effect.map(Array.getSomes));

// --- [SDKS]

const buildSignalSdkConfig = (
    options: BrowserOptions,
    signal: { readonly headers?: Record.ReadonlyRecord<string, string> | undefined; readonly batchProcessor?: RootConfig['batchProcessorConfig'] } | undefined,
    url: Option.Option<string>,
    resourceAttributes: Attributes,
): Omit<RootConfig, 'enabled' | 'instrumentations'> => {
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

const buildSession = Effect.fnUntraced(function* (config: BrowserOptions['session'], state: MutableRef.MutableRef<LifecycleState>, startTimeout: Duration.Input) {
    if (config === false) {
        return { start: Effect.void, stop: Effect.void, sessionId: Effect.succeedNone, logProcessors: Array.empty<LogRecordProcessor>(), spanProcessors: Array.empty<SpanProcessor>() };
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
    const provider: SessionProvider = { getSessionId: () => (MutableRef.get(state) === 'enabled' ? manager.getSessionId() : null) };
    const pending = MutableRef.make<Option.Option<Promise<void>>>(Option.none());
    const start = Effect.tryPromise({
        try: () => {
            const existing = MutableRef.get(pending);
            if (Option.isSome(existing)) {
                return existing.value;
            }
            const run = manager.start().finally(() => {
                MutableRef.set(pending, Option.none());
                const current = MutableRef.get(state);
                if (current !== 'starting' && current !== 'enabled') {
                    manager.shutdown();
                }
            });
            MutableRef.set(pending, Option.some(run));
            return run;
        },
        catch: (cause) => new Cause.UnknownError(cause, 'browser session manager start failed'),
    }).pipe(Effect.ignore({ log: 'Warn', message: 'browser session manager start failed' }), Effect.interruptible, Effect.timeoutOption(startTimeout), Effect.asVoid);
    return {
        start,
        stop: Effect.sync(() => {
            manager.shutdown();
        }),
        sessionId: Effect.sync(() => Option.fromNullishOr(provider.getSessionId())),
        logProcessors: [createSessionLogRecordProcessor(provider)],
        spanProcessors: [createSessionSpanProcessor(provider)],
    };
});

const buildDocument = Effect.fnUntraced(function* (config: BrowserOptions['document']) {
    if (config === false) {
        return { logProcessors: Array.empty<LogRecordProcessor>(), spanProcessors: Array.empty<SpanProcessor>() };
    }
    const { createDocumentLogRecordProcessor, createDocumentSpanProcessor, createLocationDocumentProvider } = yield* Effect.promise(() => import('@opentelemetry/browser-sdk/document'));
    const provider = createLocationDocumentProvider(config);
    return { logProcessors: [createDocumentLogRecordProcessor(provider)], spanProcessors: [createDocumentSpanProcessor(provider)] };
});

const shutdownSdk = <Sdk extends { readonly invalidConfig?: boolean; readonly shutdown: () => Promise<void> }>(sdk: Sdk, timeout: Duration.Input, message: string, cleanup: (sdk: Sdk) => void) =>
    sdk.invalidConfig === true
        ? Effect.void
        : Effect.tryPromise({
              try: () => sdk.shutdown(),
              catch: (cause) => new Cause.UnknownError(cause, message),
          }).pipe(Effect.ignore({ log: 'Warn', message }), Effect.interruptible, Effect.timeoutOption(timeout), Effect.asVoid, Effect.ensuring(Effect.sync(() => cleanup(sdk))));

const acquireSignalSdk = Effect.fnUntraced(function* <Sdk extends { readonly invalidConfig?: boolean; readonly shutdown: () => Promise<void> }, Active>(signal: 'logs' | 'traces', start: () => Sdk, cleanup: (sdk: Sdk) => void, extract: (sdk: Sdk) => Option.Option<Active>, shutdownTimeout: Duration.Input) {
    const acquired = yield* Effect.acquireRelease(
        Effect.gen(function* () {
            const sdk = start();
            if (sdk.invalidConfig === true) {
                yield* Effect.logWarning(`browser ${signal} SDK configuration invalid, ${signal} export disabled`);
                return { sdk, active: Option.none<Active>() };
            }
            const active = extract(sdk);
            if (Option.isNone(active)) {
                yield* Effect.logWarning(`browser ${signal} SDK returned an incompatible provider, ${signal} export disabled`);
                yield* shutdownSdk(sdk, shutdownTimeout, `browser ${signal} telemetry shutdown failed`, cleanup);
            }
            return { sdk, active };
        }),
        ({ sdk, active }) => (Option.isSome(active) ? shutdownSdk(sdk, shutdownTimeout, `browser ${signal} telemetry shutdown failed`, cleanup) : Effect.void),
    );
    return acquired.active;
});

const acquireLogsSdk = Effect.fnUntraced(function* (options: BrowserOptions, active: boolean, url: Option.Option<string>, resourceAttributes: Attributes, sharedProcessors: readonly LogRecordProcessor[], shutdownTimeout: Duration.Input) {
    const logsConfig = options.logs;
    if (!active || logsConfig === false) {
        return Option.none();
    }
    const processors = [...sharedProcessors, ...(logsConfig?.processors ?? [])];
    const config: LogsConfig = {
        ...buildSignalSdkConfig(options, logsConfig, url, resourceAttributes),
        ...(processors.length === 0 ? undefined : { processors }),
        ...(logsConfig?.limits === undefined ? undefined : { logRecordLimits: logsConfig.limits }),
    };
    const [{ startLogsSdk }, sdkLogs] = yield* Effect.all([Effect.promise(() => import('@opentelemetry/browser-sdk/logs')), Effect.promise(() => import('@opentelemetry/sdk-logs'))], { concurrency: 'unbounded' });
    return yield* acquireSignalSdk(
        'logs',
        () => startLogsSdk(config),
        (started) => {
            if (options.setGlobals !== false && started.loggerProvider !== undefined && logs.getLoggerProvider() === started.loggerProvider) {
                logs.disable();
            }
        },
        (started) => (started.loggerProvider instanceof sdkLogs.LoggerProvider ? Option.some(started.loggerProvider) : Option.none()),
        shutdownTimeout,
    );
});

const acquireTracesSdk = Effect.fnUntraced(function* (options: BrowserOptions, active: boolean, url: Option.Option<string>, resourceAttributes: Attributes, sharedProcessors: readonly SpanProcessor[], shutdownTimeout: Duration.Input) {
    const tracesConfig = options.traces;
    if (!active || tracesConfig === false) {
        return Option.none();
    }
    const processors = [...sharedProcessors, ...(tracesConfig?.processors ?? [])];
    const config: TracesConfig = {
        ...buildSignalSdkConfig(options, tracesConfig, url, resourceAttributes),
        ...(processors.length === 0 ? undefined : { processors }),
        ...(tracesConfig?.sampler === undefined ? undefined : { sampler: tracesConfig.sampler }),
        ...(tracesConfig?.propagators === undefined ? undefined : { propagators: [...tracesConfig.propagators] }),
        ...(tracesConfig?.contextManager === undefined ? undefined : { contextManager: tracesConfig.contextManager }),
        ...(tracesConfig?.limits === undefined ? undefined : { spanLimits: tracesConfig.limits }),
    };
    const { startTracesSdk } = yield* Effect.promise(() => import('@opentelemetry/browser-sdk/traces'));
    const owned = MutableRef.make<{ readonly propagation: unknown; readonly context: unknown }>({ propagation: undefined, context: undefined });
    return yield* acquireSignalSdk(
        'traces',
        () => {
            const beforePropagation = readOtelGlobal('propagation');
            const beforeContext = readOtelGlobal('context');
            const started = startTracesSdk(config);
            const afterPropagation = readOtelGlobal('propagation');
            const afterContext = readOtelGlobal('context');
            MutableRef.set(owned, {
                propagation: afterPropagation === beforePropagation ? undefined : afterPropagation,
                context: afterContext === beforeContext ? undefined : afterContext,
            });
            return started;
        },
        (started) => {
            if (options.setGlobals === false) {
                return;
            }
            const currentProvider = trace.getTracerProvider();
            if (started.tracerProvider !== undefined && (hasDelegate(currentProvider) ? currentProvider.getDelegate() : currentProvider) === started.tracerProvider) {
                trace.disable();
            }
            const globals = MutableRef.get(owned);
            if (globals.propagation !== undefined && readOtelGlobal('propagation') === globals.propagation) {
                propagation.disable();
            }
            if (globals.context !== undefined && readOtelGlobal('context') === globals.context) {
                context.disable();
            }
        },
        (started) => (hasForceFlush(started.tracerProvider) ? Option.some({ provider: started.tracerProvider, propagator: started.propagator }) : Option.none()),
        shutdownTimeout,
    );
});

const acquireMetrics = Effect.fnUntraced(function* (config: BrowserOptions['metrics'], url: Option.Option<string>, baseHeaders: Record.ReadonlyRecord<string, string> | undefined, resource: Parameters<typeof otelResourceLayer>[0], shutdownTimeout: Duration.Input) {
    if (Option.isNone(url) || config === false) {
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
    const producer = yield* makeProducer(config?.temporality).pipe(Effect.provide(otelResourceLayer(resource)));
    yield* registerProducer(producer, Function.constant(reader), { shutdownTimeout });
    return Option.some(reader);
});

// --- [LIFECYCLE]

const runInstrumentations = (instrumentations: readonly Instrumentation[], run: (target: Instrumentation) => void, message: string) =>
    Effect.forEach(
        instrumentations,
        (instrumentation) =>
            Effect.try({
                try: () => {
                    run(instrumentation);
                },
                catch: (cause) => new Cause.UnknownError(cause, message),
            }).pipe(Effect.annotateLogs({ instrumentation: instrumentation.instrumentationName }), Effect.ignore({ log: 'Warn', message })),
        { discard: true },
    );

const createLifecycle = (
    state: MutableRef.MutableRef<LifecycleState>,
    instrumentations: readonly Instrumentation[],
    deps: InstrumentationDeps,
    session: { readonly start: Effect.Effect<void>; readonly stop: Effect.Effect<void>; readonly sessionId: Effect.Effect<Option.Option<string>> },
    flushTargets: readonly { readonly forceFlush: () => Promise<void> }[],
    flushTimeout: Duration.Input,
) => {
    const gate = Semaphore.makeUnsafe(1);
    const withGate = <A>(effect: Effect.Effect<A>) => gate.withPermit(Effect.uninterruptible(effect));
    const enable = withGate(
        Effect.gen(function* () {
            if (MutableRef.get(state) !== 'disabled') {
                return;
            }
            MutableRef.set(state, 'starting');
            yield* session.start;
            MutableRef.set(state, 'enabled');
            yield* runInstrumentations(instrumentations, (target) => target.enable(deps), 'browser instrumentation enable failed');
        }),
    );
    const stopTo = (next: 'disabled' | 'closed') =>
        withGate(
            Effect.gen(function* () {
                const previous = MutableRef.get(state);
                if (previous === 'closed') {
                    return;
                }
                MutableRef.set(state, next);
                if (previous === 'enabled') {
                    yield* runInstrumentations(instrumentations, (target) => target.disable(), 'browser instrumentation disable failed');
                    yield* session.stop;
                }
            }),
        );
    const flush = Effect.forEach(
        flushTargets,
        (target) =>
            Effect.tryPromise({
                try: () => target.forceFlush(),
                catch: (cause) => new Cause.UnknownError(cause, 'browser telemetry flush failed'),
            }).pipe(Effect.ignore),
        { concurrency: 'unbounded', discard: true },
    ).pipe(Effect.timeoutOption(flushTimeout), Effect.when(Effect.sync(() => MutableRef.get(state) !== 'closed')), Effect.asVoid);
    return { close: stopTo('closed'), service: { enable, disable: stopTo('disabled'), flush, sessionId: session.sessionId } };
};

const registerUnloadFlush = Effect.fnUntraced(function* (flush: Effect.Effect<void>) {
    const run = Effect.runForkWith(yield* Effect.context<never>());
    const signal = yield* Effect.abortSignal;
    const trigger = () => {
        run(flush, { signal });
    };
    document.addEventListener(
        'visibilitychange',
        () => {
            if (document.visibilityState === 'hidden') {
                trigger();
            }
        },
        { signal },
    );
    window.addEventListener('pagehide', trigger, { signal });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const buildBrowserSdkLayer = Effect.fnUntraced(function* (options: BrowserOptions): Effect.fn.Return<Layer.Layer<BrowserTelemetry>, never, Scope.Scope> {
    const isBrowser = typeof window !== 'undefined' && typeof document !== 'undefined' && typeof navigator !== 'undefined' && typeof window.addEventListener === 'function' && typeof document.addEventListener === 'function';
    const signals = isBrowser ? yield* resolveSignals(options) : Option.none();
    if (Option.isNone(signals)) {
        return Layer.succeed(BrowserTelemetry, { enable: Effect.void, disable: Effect.void, flush: Effect.void, sessionId: Effect.succeedNone });
    }
    const { logsUrl, tracesUrl, metricsUrl, logsActive, tracesActive, selfUrls } = signals.value;
    const hasEventSignals = logsActive || tracesActive;
    const state = MutableRef.make<LifecycleState>('disabled');
    const flushTimeout = options.flushTimeout ?? Duration.seconds(2);
    const shutdownTimeout = options.shutdownTimeout ?? Duration.seconds(3);
    const [{ browserDetector }, session, doc, instrumentations] = yield* Effect.all(
        [
            Effect.promise(() => import('@opentelemetry/browser-sdk/browser-detector')),
            buildSession(!hasEventSignals && options.session === undefined ? false : options.session, state, flushTimeout),
            buildDocument(hasEventSignals ? options.document : false),
            loadInstrumentations(options.instrumentations, { logs: logsActive, traces: tracesActive }, selfUrls),
        ],
        { concurrency: 'unbounded' },
    );
    const resource = { ...options.resource, attributes: { ...browserDetector.detect().attributes, ...options.resource.attributes } };
    const resourceAttributes = configToAttributes(resource);
    const [logsSdk, tracesSdk, metrics] = yield* Effect.all(
        [
            acquireLogsSdk(options, logsActive, logsUrl, resourceAttributes, [...session.logProcessors, ...doc.logProcessors], shutdownTimeout),
            acquireTracesSdk(options, tracesActive, tracesUrl, resourceAttributes, [...session.spanProcessors, ...doc.spanProcessors], shutdownTimeout),
            acquireMetrics(options.metrics, metricsUrl, options.headers, resource, shutdownTimeout),
        ],
        { concurrency: 'unbounded' },
    );
    const activeBySignal = { logs: Option.isSome(logsSdk), traces: Option.isSome(tracesSdk) };
    const activeInstrumentations = [...instrumentations.filter(({ signal }) => activeBySignal[signal]).map(Struct.get('instance')), ...(activeBySignal.logs || activeBySignal.traces ? (options.extraInstrumentations ?? []) : [])];
    const deps: InstrumentationDeps = {
        ...(Option.isNone(tracesSdk) ? undefined : { tracerProvider: tracesSdk.value.provider, ...(tracesSdk.value.propagator === undefined ? undefined : { propagator: tracesSdk.value.propagator }) }),
        ...(Option.isNone(logsSdk) ? undefined : { loggerProvider: logsSdk.value }),
    };
    const flushTargets = [...Option.toArray(logsSdk), ...tracesSdk.pipe(Option.map(Struct.get('provider')), Option.toArray), ...Option.toArray(metrics)];
    const lifecycle = createLifecycle(state, activeInstrumentations, deps, session, flushTargets, flushTimeout);
    yield* Effect.addFinalizer(() => lifecycle.close);
    if (options.enabled !== false) {
        yield* lifecycle.service.enable;
    }
    if (flushTargets.length > 0) {
        yield* registerUnloadFlush(lifecycle.service.flush);
    }
    const tracerLayer = Option.match(tracesSdk, { onNone: Function.constant(Layer.empty), onSome: ({ provider }) => Layer.provide(otelTracerLayerWithout, Layer.provide(otelTracerLayerTracer, Layer.succeed(OtelTracerProvider, provider))) });
    const loggerLayer = Option.match(logsSdk, { onNone: Function.constant(Layer.empty), onSome: (provider) => Layer.provide(otelLoggerLayer({}), Layer.succeed(OtelLoggerProvider, provider)) });
    const metricsLayer = Option.isSome(metrics) && options.metrics !== false && options.metrics?.runtime !== false ? Metric.enableRuntimeMetricsLayer : Layer.empty;
    return Layer.mergeAll(Layer.succeed(BrowserTelemetry, lifecycle.service), tracerLayer, loggerLayer, metricsLayer);
}, Layer.unwrap);

// --- [EXPORTS] -------------------------------------------------------------------------

export { BrowserTelemetry };
