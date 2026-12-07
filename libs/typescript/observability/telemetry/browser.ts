import * as OtelLogger from '@effect/opentelemetry/OtelLogger';
import * as OtelMetrics from '@effect/opentelemetry/OtelMetrics';
import * as OtelTracer from '@effect/opentelemetry/OtelTracer';
import * as Resource from '@effect/opentelemetry/Resource';
import * as WebSdk from '@effect/opentelemetry/WebSdk';
import { type Attributes, context, logs, propagation, type TextMapPropagator, type TracerProvider, trace } from '@opentelemetry/api';
import type { Instrumentation, InstrumentationDeps } from '@opentelemetry/browser-api';
import type { LogsConfig, RootConfig, TracesConfig } from '@opentelemetry/browser-sdk';
import type { LocationDocumentProviderConfig } from '@opentelemetry/browser-sdk/document';
import type { SessionIdGenerator, SessionProvider, SessionStore } from '@opentelemetry/browser-sdk/session';
import type { LogRecordProcessor } from '@opentelemetry/sdk-logs';
import type { SpanProcessor } from '@opentelemetry/sdk-trace';
import { Array, Cause, Context, Duration, Effect, Function, Layer, Logger, type LogLevel, Metric, MutableRef, Option, Predicate, Record, Result, type Scope, Semaphore, Struct } from 'effect';
import { LogFilter } from '#/log-filter';
import { LogRecord } from '#/log-record';
import { OtelRuntime } from '#/otel-runtime';

// --- [TYPES] ---------------------------------------------------------------------------

type LifecycleState = 'disabled' | 'starting' | 'enabled' | 'closed';

type InstrumentationConfigs = {
    readonly [K in keyof typeof INSTRUMENTATIONS]?: Parameters<(typeof INSTRUMENTATIONS)[K]['load']>[0];
};

interface SignalBaseOptions {
    readonly url?: string | undefined;
    readonly headers?: Record.ReadonlyRecord<string, string> | undefined;
}

interface BrowserOptions {
    readonly resource: Parameters<typeof Resource.configToAttributes>[0];
    readonly baseUrl?: string | undefined;
    readonly headers?: Record.ReadonlyRecord<string, string> | undefined;
    readonly enabled?: boolean | undefined;
    readonly setGlobals?: boolean | undefined;
    readonly logLevel?: RootConfig['logLevel'];
    readonly batchProcessor?: RootConfig['batchProcessorConfig'];
    readonly logs?: false | (SignalBaseOptions & { readonly batchProcessor?: RootConfig['batchProcessorConfig']; readonly processors?: readonly LogRecordProcessor[] | undefined; readonly limits?: LogsConfig['logRecordLimits'] }) | undefined;
    readonly traces?:
        | false
        | (SignalBaseOptions & {
              readonly batchProcessor?: RootConfig['batchProcessorConfig'];
              readonly processors?: readonly SpanProcessor[] | undefined;
              readonly sampler?: TracesConfig['sampler'];
              readonly propagators?: readonly TextMapPropagator[] | undefined;
              readonly contextManager?: TracesConfig['contextManager'];
              readonly limits?: TracesConfig['spanLimits'];
          })
        | undefined;
    readonly metrics?: false | (SignalBaseOptions & { readonly interval?: Duration.Input | undefined; readonly timeout?: Duration.Input | undefined; readonly temporality?: OtelMetrics.TemporalityPreference | undefined; readonly runtime?: boolean | undefined }) | undefined;
    readonly session?: false | { readonly maxDuration?: Duration.Input | undefined; readonly inactivityTimeout?: Duration.Input | undefined; readonly store?: SessionStore | undefined; readonly idGenerator?: SessionIdGenerator | undefined } | undefined;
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
    static readonly sdkLayer = WebSdk.layer;
    static readonly layer = (options: BrowserOptions): Layer.Layer<BrowserTelemetry> => Layer.provideMerge(LogFilter.layer({ level: options.level, scopes: options.filter }), Layer.provideMerge(buildBrowserSdkLayer(options), LogRecord.layer(options.sinks ?? [Logger.consolePrettyBrowser()])));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SIGNALS]

const hasForceFlush = (provider: TracerProvider | undefined): provider is TracerProvider & { readonly forceFlush: () => Promise<void> } => Predicate.isObject(provider) && Predicate.hasProperty(provider, 'forceFlush') && Predicate.isFunction(provider.forceFlush);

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
    const base = document.baseURI || (typeof location === 'undefined' ? '' : location.href);
    const parsed = trimmed === '' ? null : (URL.parse(trimmed) ?? (base === '' ? null : URL.parse(trimmed, base)));
    return Option.fromNullishOr(parsed).pipe(Option.filter((url) => url.protocol === 'http:' || url.protocol === 'https:'));
};

const resolveSignalUrl = (signal: 'logs' | 'traces' | 'metrics', config: false | { readonly url?: string | undefined } | undefined, base: Option.Option<URL>): Effect.Effect<Option.Option<string>> =>
    config === false
        ? Effect.succeedNone
        : Option.fromUndefinedOr(config?.url).pipe(
              Option.match({
                  onNone: () =>
                      base.pipe(
                          Option.map((url) => `${url.origin}${url.pathname.replace(/\/+$/u, '')}/v1/${signal}${url.search}`),
                          Effect.succeed,
                      ),
                  onSome: (rawUrl) =>
                      Option.match(parseHttpUrl(rawUrl), {
                          onNone: () => Effect.logWarning('invalid browser OTLP signal url').pipe(Effect.annotateLogs({ signal, url: rawUrl }), Effect.as(Option.none<string>())),
                          onSome: (parsed) => Effect.succeedSome(`${parsed.origin}${parsed.pathname}${parsed.search}`),
                      }),
              }),
          );

const resolveSignals = Effect.fnUntraced(function* (options: BrowserOptions) {
    const parsedBase = options.baseUrl === undefined ? Option.none<URL>() : parseHttpUrl(options.baseUrl);
    yield* Effect.logWarning('invalid browser OTLP baseUrl').pipe(Effect.annotateLogs({ baseUrl: options.baseUrl }), Effect.when(Effect.succeed(options.baseUrl !== undefined && Option.isNone(parsedBase))));
    const [logsUrl, tracesUrl, metricsUrl] = yield* Effect.all([resolveSignalUrl('logs', options.logs, parsedBase), resolveSignalUrl('traces', options.traces, parsedBase), resolveSignalUrl('metrics', options.metrics, parsedBase)]);
    const logsActive = Option.isSome(logsUrl) || (options.logs !== false && (options.logs?.processors?.length ?? 0) > 0);
    const tracesActive = Option.isSome(tracesUrl) || (options.traces !== false && (options.traces?.processors?.length ?? 0) > 0);
    return logsActive || tracesActive || Option.isSome(metricsUrl) ? Option.some({ logsUrl, tracesUrl, metricsUrl, logsActive, tracesActive, selfUrls: Array.dedupe([...Option.toArray(logsUrl), ...Option.toArray(tracesUrl), ...Option.toArray(metricsUrl)]) }) : Option.none();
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

const INSTRUMENTATION_TABLE: { readonly [K in keyof typeof INSTRUMENTATIONS]: { readonly signal: 'logs' | 'traces'; readonly defaultEnabled: boolean; readonly load: (config: InstrumentationConfigs[K] | undefined, selfUrls: readonly string[]) => Promise<Instrumentation> } } = INSTRUMENTATIONS;

const loadInstrumentation = <K extends keyof typeof INSTRUMENTATIONS>(key: K, configs: InstrumentationConfigs | undefined, activeSignals: { readonly logs: boolean; readonly traces: boolean }, selfUrls: readonly string[]) => {
    const entry = INSTRUMENTATION_TABLE[key];
    const config = configs?.[key];
    const enabled = activeSignals[entry.signal] && config !== false && (config !== undefined || entry.defaultEnabled);
    return enabled
        ? Result.succeed(
              Effect.tryPromise({
                  try: () => entry.load(config, selfUrls),
                  catch: (cause) => new Cause.UnknownError(cause, 'browser instrumentation failed to load'),
              }).pipe(
                  Effect.map((instance) => ({ signal: entry.signal, instance })),
                  Effect.tapError((error) => Effect.logWarning('browser instrumentation failed to load', Cause.fail(error)).pipe(Effect.annotateLogs({ instrumentation: key }))),
                  Effect.option,
              ),
          )
        : Result.failVoid;
};

const loadInstrumentations = (configs: false | InstrumentationConfigs | undefined, activeSignals: { readonly logs: boolean; readonly traces: boolean }, selfUrls: readonly string[]) =>
    configs === false || (!activeSignals.logs && !activeSignals.traces)
        ? Effect.succeed(Array.empty<{ readonly signal: 'logs' | 'traces'; readonly instance: Instrumentation }>())
        : Effect.all(
              Array.filterMap(Struct.keys(INSTRUMENTATIONS), (key) => loadInstrumentation(key, configs, activeSignals, selfUrls)),
              { concurrency: 'unbounded' },
          ).pipe(Effect.map(Array.getSomes));

// --- [SDKS]

const buildSignalSdkConfig = <Processor>(
    options: BrowserOptions,
    signal: { readonly headers?: Record.ReadonlyRecord<string, string> | undefined; readonly batchProcessor?: RootConfig['batchProcessorConfig']; readonly processors?: readonly Processor[] | undefined } | undefined,
    url: Option.Option<string>,
    resourceAttributes: Attributes,
    sharedProcessors: readonly Processor[],
) => {
    const headers = mergeHeaders(options.headers, signal?.headers);
    const batchProcessor = signal?.batchProcessor ?? options.batchProcessor;
    const processors = [...sharedProcessors, ...(signal?.processors ?? [])];
    const exportConfig = Option.map(url, (resolvedUrl) => ({ url: resolvedUrl, ...(headers === undefined ? undefined : { headers }) }));
    return {
        serviceName: options.resource.serviceName,
        ...(options.resource.serviceVersion === undefined ? undefined : { serviceVersion: options.resource.serviceVersion }),
        resourceAttributes: { ...resourceAttributes },
        ...(options.setGlobals === undefined ? undefined : { setGlobals: options.setGlobals }),
        ...(options.logLevel === undefined ? undefined : { logLevel: options.logLevel }),
        ...(batchProcessor === undefined ? undefined : { batchProcessorConfig: batchProcessor }),
        ...(processors.length === 0 ? undefined : { processors }),
        ...Record.getSomes({ exportConfig }),
    };
};

const startSessionManager = (manager: { readonly start: () => Promise<void>; readonly shutdown: () => void }, pending: MutableRef.MutableRef<Option.Option<Promise<void>>>, state: MutableRef.MutableRef<LifecycleState>) => () =>
    pending.pipe(
        MutableRef.get,
        Option.getOrElse(() => {
            const run = manager.start().finally(() => {
                MutableRef.set(pending, Option.none());
                const current = MutableRef.get(state);
                Option.toArray(current !== 'starting' && current !== 'enabled' ? Option.some(manager) : Option.none()).forEach((active) => active.shutdown());
            });
            MutableRef.set(pending, Option.some(run));
            return run;
        }),
    );

const buildSession = (config: BrowserOptions['session'], state: MutableRef.MutableRef<LifecycleState>, startTimeout: Duration.Input) =>
    config === false
        ? Effect.succeed({ start: Effect.void, stop: Effect.void, sessionId: Effect.succeedNone, logProcessors: Array.empty<LogRecordProcessor>(), spanProcessors: Array.empty<SpanProcessor>() })
        : Effect.gen(function* () {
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
                  try: startSessionManager(manager, pending, state),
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
    return config === false
        ? { logProcessors: Array.empty<LogRecordProcessor>(), spanProcessors: Array.empty<SpanProcessor>() }
        : yield* Effect.promise(() => import('@opentelemetry/browser-sdk/document')).pipe(
              Effect.map(({ createDocumentLogRecordProcessor, createDocumentSpanProcessor, createLocationDocumentProvider }) => {
                  const provider = createLocationDocumentProvider(config);
                  return { logProcessors: [createDocumentLogRecordProcessor(provider)], spanProcessors: [createDocumentSpanProcessor(provider)] };
              }),
          );
});

const acquireSignalSdk = Effect.fnUntraced(function* <Sdk extends { readonly invalidConfig?: boolean; readonly shutdown: () => Promise<void> }, Active>(signal: 'logs' | 'traces', start: () => Sdk, cleanup: (sdk: Sdk) => void, extract: (sdk: Sdk) => Option.Option<Active>, shutdownTimeout: Duration.Input) {
    const acquired = yield* Effect.acquireRelease(
        Effect.gen(function* () {
            const sdk = start();
            const activate = Effect.gen(function* () {
                const active = extract(sdk);
                yield* Effect.logWarning(`browser ${signal} SDK returned an incompatible provider, ${signal} export disabled`).pipe(Effect.andThen(OtelRuntime.shutdown(sdk, shutdownTimeout, `browser ${signal} telemetry shutdown failed`, cleanup)), Effect.when(Effect.succeed(Option.isNone(active))));
                return { sdk, active };
            });
            return yield* sdk.invalidConfig === true ? Effect.logWarning(`browser ${signal} SDK configuration invalid, ${signal} export disabled`).pipe(Effect.as({ sdk, active: Option.none<Active>() })) : activate;
        }),
        ({ sdk, active }) => (Option.isSome(active) ? OtelRuntime.shutdown(sdk, shutdownTimeout, `browser ${signal} telemetry shutdown failed`, cleanup) : Effect.void),
    );
    return acquired.active;
});

const acquireLogsSdk = (options: BrowserOptions, active: boolean, url: Option.Option<string>, resourceAttributes: Attributes, sharedProcessors: readonly LogRecordProcessor[], shutdownTimeout: Duration.Input) => {
    const logsConfig = options.logs;
    return !active || logsConfig === false
        ? Effect.succeedNone
        : Effect.gen(function* () {
              const config: LogsConfig = { ...buildSignalSdkConfig(options, logsConfig, url, resourceAttributes, sharedProcessors), ...(logsConfig?.limits === undefined ? undefined : { logRecordLimits: logsConfig.limits }) };
              const [{ startLogsSdk }, sdkLogs] = yield* Effect.all([Effect.promise(() => import('@opentelemetry/browser-sdk/logs')), Effect.promise(() => import('@opentelemetry/sdk-logs'))], { concurrency: 'unbounded' });
              return yield* acquireSignalSdk(
                  'logs',
                  () => startLogsSdk(config),
                  (started) => {
                      Option.toArray(options.setGlobals !== false && started.loggerProvider !== undefined && logs.getLoggerProvider() === started.loggerProvider ? Option.some(logs) : Option.none()).forEach((api) => api.disable());
                  },
                  (started) => (started.loggerProvider instanceof sdkLogs.LoggerProvider ? Option.some(started.loggerProvider) : Option.none()),
                  shutdownTimeout,
              );
          });
};

const cleanupTraceGlobals = (setGlobals: boolean | undefined, tracerProvider: TracerProvider | undefined, owned: MutableRef.MutableRef<{ readonly propagation: unknown; readonly context: unknown }>): void => {
    Option.toArray(setGlobals === false ? Option.none() : owned.pipe(MutableRef.get, Option.some)).forEach((globals) => {
        const currentProvider = OtelRuntime.unwrapTracerProvider(trace.getTracerProvider());
        [
            ...(tracerProvider !== undefined && currentProvider === tracerProvider ? [() => trace.disable()] : []),
            ...(globals.propagation !== undefined && OtelRuntime.readGlobal('propagation') === globals.propagation ? [() => propagation.disable()] : []),
            ...(globals.context !== undefined && OtelRuntime.readGlobal('context') === globals.context ? [() => context.disable()] : []),
        ].forEach((disable) => disable());
    });
};

const acquireTracesSdk = (options: BrowserOptions, active: boolean, url: Option.Option<string>, resourceAttributes: Attributes, sharedProcessors: readonly SpanProcessor[], shutdownTimeout: Duration.Input) => {
    const tracesConfig = options.traces;
    return !active || tracesConfig === false
        ? Effect.succeedNone
        : Effect.gen(function* () {
              const config: TracesConfig = {
                  ...buildSignalSdkConfig(options, tracesConfig, url, resourceAttributes, sharedProcessors),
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
                      const beforePropagation = OtelRuntime.readGlobal('propagation');
                      const beforeContext = OtelRuntime.readGlobal('context');
                      const started = startTracesSdk(config);
                      const afterPropagation = OtelRuntime.readGlobal('propagation');
                      const afterContext = OtelRuntime.readGlobal('context');
                      MutableRef.set(owned, {
                          propagation: afterPropagation === beforePropagation ? undefined : afterPropagation,
                          context: afterContext === beforeContext ? undefined : afterContext,
                      });
                      return started;
                  },
                  (started) => cleanupTraceGlobals(options.setGlobals, started.tracerProvider, owned),
                  (started) => (hasForceFlush(started.tracerProvider) ? Option.some({ provider: started.tracerProvider, propagator: started.propagator }) : Option.none()),
                  shutdownTimeout,
              );
          });
};

const acquireMetrics = (config: BrowserOptions['metrics'], url: Option.Option<string>, baseHeaders: Record.ReadonlyRecord<string, string> | undefined, resource: Parameters<typeof Resource.layer>[0], shutdownTimeout: Duration.Input) =>
    config === false
        ? Effect.succeedNone
        : Option.match(url, {
              onNone: () => Effect.succeedNone,
              onSome: Effect.fnUntraced(function* (resolvedUrl) {
                  const [{ PeriodicExportingMetricReader }, { OTLPMetricExporter }, resourceContext] = yield* Effect.all([Effect.promise(() => import('@opentelemetry/sdk-metrics')), Effect.promise(() => import('@opentelemetry/exporter-metrics-otlp-http')), Layer.build(Resource.layer(resource))], {
                      concurrency: 'unbounded',
                  });
                  const headers = mergeHeaders(baseHeaders, config?.headers);
                  const intervalMs = toPositiveDuration(config?.interval, Duration.toMillis);
                  const rawTimeoutMs = toPositiveDuration(config?.timeout, Duration.toMillis);
                  const timeoutMs = rawTimeoutMs !== undefined && intervalMs !== undefined ? Math.min(intervalMs, rawTimeoutMs) : rawTimeoutMs;
                  const reader = new PeriodicExportingMetricReader({
                      exporter: new OTLPMetricExporter({ url: resolvedUrl, ...(headers === undefined ? undefined : { headers }) }),
                      ...(intervalMs === undefined ? undefined : { exportIntervalMillis: intervalMs }),
                      ...(timeoutMs === undefined ? undefined : { exportTimeoutMillis: timeoutMs }),
                  });
                  const producer = yield* OtelMetrics.makeProducer(config?.temporality).pipe(Effect.provide(resourceContext));
                  yield* OtelMetrics.registerProducer(producer, Function.constant(reader), { shutdownTimeout });
                  return Option.some(reader);
              }),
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
            MutableRef.set(state, 'starting');
            yield* session.start;
            MutableRef.set(state, 'enabled');
            yield* runInstrumentations(instrumentations, (target) => target.enable(deps), 'browser instrumentation enable failed');
        }).pipe(Effect.when(Effect.sync(() => MutableRef.get(state) === 'disabled'))),
    );
    const stopTo = (next: 'disabled' | 'closed') =>
        withGate(
            Effect.gen(function* () {
                const previous = MutableRef.get(state);
                MutableRef.set(state, next);
                yield* runInstrumentations(instrumentations, (target) => target.disable(), 'browser instrumentation disable failed').pipe(Effect.andThen(session.stop), Effect.when(Effect.succeed(previous === 'enabled')));
            }).pipe(Effect.when(Effect.sync(() => MutableRef.get(state) !== 'closed'))),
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
    document.addEventListener('visibilitychange', () => (document.visibilityState === 'hidden' ? trigger() : undefined), { signal });
    window.addEventListener('pagehide', trigger, { signal });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const buildBrowserSdkLayer = Effect.fnUntraced(function* (options: BrowserOptions): Effect.fn.Return<Layer.Layer<BrowserTelemetry>, never, Scope.Scope> {
    const isBrowser = typeof window !== 'undefined' && typeof document !== 'undefined' && typeof navigator !== 'undefined' && typeof window.addEventListener === 'function' && typeof document.addEventListener === 'function';
    const signals = isBrowser ? yield* resolveSignals(options) : Option.none();
    return yield* Option.match(signals, {
        onNone: () => Effect.succeed(Layer.succeed(BrowserTelemetry, { enable: Effect.void, disable: Effect.void, flush: Effect.void, sessionId: Effect.succeedNone })),
        onSome: Effect.fnUntraced(function* ({ logsUrl, tracesUrl, metricsUrl, logsActive, tracesActive, selfUrls }) {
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
            const resourceAttributes = Resource.configToAttributes(resource);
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
                ...Option.match(tracesSdk, {
                    onNone: () => ({}),
                    onSome: ({ provider, propagator }) => ({ tracerProvider: provider, ...(propagator === undefined ? undefined : { propagator }) }),
                }),
                ...Record.getSomes({ loggerProvider: logsSdk }),
            };
            const flushTargets = [...Option.toArray(logsSdk), ...Option.match(tracesSdk, { onNone: () => [], onSome: ({ provider }) => [provider] }), ...Option.toArray(metrics)];
            const lifecycle = createLifecycle(state, activeInstrumentations, deps, session, flushTargets, flushTimeout);
            yield* Effect.addFinalizer(() => lifecycle.close);
            yield* lifecycle.service.enable.pipe(Effect.when(Effect.succeed(options.enabled !== false)));
            yield* registerUnloadFlush(lifecycle.service.flush).pipe(Effect.when(Effect.succeed(flushTargets.length > 0)));
            const tracerLayer = Option.match(tracesSdk, { onNone: Function.constant(Layer.empty), onSome: ({ provider }) => Layer.provide(OtelTracer.layerWithoutOtelTracer, Layer.provide(OtelTracer.layerTracer, Layer.succeed(OtelTracer.OtelTracerProvider, provider))) });
            const loggerLayer = Option.match(logsSdk, { onNone: Function.constant(Layer.empty), onSome: (provider) => Layer.provide(OtelLogger.layer({}), Layer.succeed(OtelLogger.OtelLoggerProvider, provider)) });
            const metricsLayer = Option.isSome(metrics) && options.metrics !== false && options.metrics?.runtime !== false ? Metric.enableRuntimeMetricsLayer : Layer.empty;
            return Layer.mergeAll(Layer.succeed(BrowserTelemetry, lifecycle.service), tracerLayer, loggerLayer, metricsLayer);
        }),
    });
}, Layer.unwrap);

// --- [EXPORTS] -------------------------------------------------------------------------

export { BrowserTelemetry };
