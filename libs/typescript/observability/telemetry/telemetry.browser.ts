import { OtelLogger, OtelTracer, Resource } from '@effect/opentelemetry';
import { context, logs, propagation, trace } from '@opentelemetry/api';
import type { Instrumentation, InstrumentationDeps } from '@opentelemetry/browser-api';
import type { LogsConfig, RootConfig, TracesConfig } from '@opentelemetry/browser-sdk';
import type { LocationDocumentProviderConfig } from '@opentelemetry/browser-sdk/document';
import type { SessionIdGenerator, SessionStore } from '@opentelemetry/browser-sdk/session';
import { detectResources, resourceFromAttributes } from '@opentelemetry/resources';
import { LoggerProvider } from '@opentelemetry/sdk-logs';
import type { SpanProcessor } from '@opentelemetry/sdk-trace';
import { ATTR_ERROR_TYPE, ATTR_URL_FULL, ATTR_URL_PATH, ATTR_URL_QUERY } from '@opentelemetry/semantic-conventions';
import { ATTR_SESSION_ID, ATTR_SESSION_PREVIOUS_ID, EVENT_SESSION_END, EVENT_SESSION_START } from '@opentelemetry/semantic-conventions/incubating';
import { Array, Cause, Context, Deferred, Duration, Effect, Fiber, FiberHandle, Function, Latch, Layer, Logger, Metric, MutableRef, Option, Predicate, Record, Result, String, Struct, Tracer, UndefinedOr, flow } from 'effect';
import { FetchHttpClient, Headers, HttpClient, HttpClientResponse, Url } from 'effect/http';
import { OtlpExporter, OtlpLogger, OtlpMetrics, OtlpSerialization, OtlpTracer } from 'effect/observability';
import { LogRecord } from '#/logs/record';
import { OperationMetrics } from '#/metrics/operation';
import { Telemetry } from '#/telemetry';

// --- [TYPES] ---------------------------------------------------------------------------

type ExportConfig = NonNullable<LogsConfig['exportConfig']>;

interface BrowserOptions extends Pick<RootConfig, 'setGlobals' | 'logLevel' | 'batchProcessorConfig' | 'resourceDetectors'>, NonNullable<Parameters<typeof LogRecord.layer>[1]> {
    readonly resource: Parameters<typeof Resource.configToAttributes>[0];
    readonly baseUrl?: string | undefined;
    readonly headers?: Record.ReadonlyRecord<string, string> | undefined;
    readonly consent?: boolean | undefined;
    readonly sanitizeUrl?: ((url: string) => string) | undefined;
    readonly logs?: false | (ExportConfig & Pick<LogsConfig, 'batchProcessorConfig' | 'logRecordLimits' | 'processors'>) | undefined;
    readonly traces?: false | (ExportConfig & Pick<TracesConfig, 'batchProcessorConfig' | 'spanLimits' | 'processors' | 'sampler' | 'propagators' | 'contextManager'>) | undefined;
    readonly metrics?: false | (ExportConfig & Omit<Parameters<typeof OtlpMetrics.layer>[0], 'resource' | 'url' | 'headers' | 'shutdownTimeout'> & { readonly timeout?: Duration.Input | undefined; readonly fiberMetrics?: boolean | undefined }) | undefined;
    readonly session?: false | { readonly maxDuration?: Duration.Input | undefined; readonly inactivityTimeout?: Duration.Input | undefined; readonly store?: SessionStore | undefined; readonly idGenerator?: SessionIdGenerator | undefined } | undefined;
    readonly document?: false | LocationDocumentProviderConfig | undefined;
    readonly instrumentations?: false | { readonly [K in keyof typeof INSTRUMENTATIONS]?: boolean | ConstructorParameters<Awaited<ReturnType<(typeof INSTRUMENTATIONS)[K]['load']>>>[0] } | undefined;
    readonly extraInstrumentations?: readonly Instrumentation[] | undefined;
    readonly flushTimeout?: Duration.Input | undefined;
    readonly shutdownTimeout?: Duration.Input | undefined;
}

class BrowserTelemetry extends Context.Service<BrowserTelemetry, { readonly enable: Effect.Effect<void>; readonly disable: Effect.Effect<void>; readonly sessionId: Effect.Effect<Option.Option<string>> }>()('@rasm/telemetry/telemetry.browser/BrowserTelemetry') {
    static readonly layer = (options: BrowserOptions): Layer.Layer<BrowserTelemetry | OtlpExporter.Flusher> =>
        Effect.suspend(() => UndefinedOr.match(globalThis.document, { onUndefined: () => startWorker(options), onDefined: (page) => startPage(page, options) })).pipe(
            Layer.unwrap,
            (exporters) => LogRecord.layer(exporters, { ...options, loggers: options.loggers ?? [Logger.consolePrettyBrowser()] }),
            Layer.provideMerge(Telemetry.layerFlusher(options.flushTimeout ?? '2 seconds')),
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const positive = flow(Option.fromUndefinedOr<Duration.Input | undefined>, Option.flatMap(Duration.fromInput), Option.filter(Duration.isPositive));

const withoutSecrets = flow(Url.setUsername(''), Url.setPassword(''), Url.setHash(''));

const attempt = <A>(subject: string, run: (signal: AbortSignal) => Promise<A>) => Effect.tryPromise({ try: run, catch: (cause) => new Cause.UnknownError(cause, `${subject} failed`) }).pipe(Effect.tapError(Effect.logWarning), Effect.option);

const when = <A>(isWanted: boolean, subject: string, run: () => Promise<A>) => (isWanted ? attempt(subject, run) : Effect.succeedNone);

const parseUrl = Effect.fnUntraced(function* (option: string, raw: string, origin: string | undefined) {
    const url = Option.liftPredicate(raw.trim(), String.isNonEmpty).pipe(
        Option.flatMap((address) => Result.getSuccess(Url.fromString(address, origin))),
        Option.filter(({ protocol }) => ['http:', 'https:'].includes(protocol)),
        Option.map(withoutSecrets),
    );
    yield* Option.isNone(url) ? Effect.logWarning('invalid browser OTLP address').pipe(Effect.annotateLogs({ option, url: raw })) : Effect.void;
    return url;
});

const INSTRUMENTATIONS = {
    webVitals: { signal: 'logs', enabled: true, load: () => import('@opentelemetry/browser-instrumentation/experimental/web-vitals').then(Struct.get('WebVitalsInstrumentation')) },
    errors: { signal: 'logs', enabled: true, load: () => import('@opentelemetry/browser-instrumentation/experimental/errors').then(Struct.get('ErrorsInstrumentation')) },
    fetch: { signal: 'traces', enabled: true, load: () => import('@opentelemetry/browser-instrumentation/experimental/fetch').then(Struct.get('FetchInstrumentation')) },
    xhr: { signal: 'traces', enabled: false, load: () => import('@opentelemetry/browser-instrumentation/experimental/xhr').then(Struct.get('XhrInstrumentation')) },
    documentLoad: { signal: 'traces', enabled: true, load: () => import('@opentelemetry/browser-instrumentation/experimental/document-load').then(({ DocumentLoadInstrumentation }) => DocumentLoadInstrumentation.bind(undefined, {})) },
    navigation: { signal: 'logs', enabled: true, load: () => import('@opentelemetry/browser-instrumentation/experimental/navigation').then(Struct.get('NavigationInstrumentation')) },
    navigationTiming: { signal: 'logs', enabled: false, load: () => import('@opentelemetry/browser-instrumentation/experimental/navigation-timing').then(({ NavigationTimingInstrumentation }) => NavigationTimingInstrumentation.bind(undefined, {})) },
    resourceTiming: { signal: 'logs', enabled: false, load: () => import('@opentelemetry/browser-instrumentation/experimental/resource-timing').then(Struct.get('ResourceTimingInstrumentation')) },
    elementTiming: { signal: 'logs', enabled: false, load: () => import('@opentelemetry/browser-instrumentation/experimental/element-timing').then(({ ElementTimingInstrumentation }) => ElementTimingInstrumentation.bind(undefined, {})) },
    userAction: { signal: 'logs', enabled: false, load: () => import('@opentelemetry/browser-instrumentation/experimental/user-action').then(Struct.get('UserActionInstrumentation')) },
    longAnimationFrame: { signal: 'logs', enabled: false, load: () => import('@opentelemetry/browser-instrumentation/experimental/long-animation-frame').then(Struct.get('LongAnimationFrameInstrumentation')) },
    console: { signal: 'logs', enabled: false, load: () => import('@opentelemetry/browser-instrumentation/experimental/console').then(Struct.get('ConsoleInstrumentation')) },
} as const;

const loadInstrumentation = (load: () => Promise<new (config: object) => Instrumentation>, { ignoreUrls = [], ...config }: { readonly ignoreUrls?: readonly (string | RegExp)[] }, { exportUrls, ...shared }: { readonly exportUrls: readonly string[]; readonly sanitizeUrl: (url: string) => string }) =>
    load().then((Loaded) => new Loaded({ applyCustomAttributes: (_: unknown, thrown: unknown) => ({ [ATTR_ERROR_TYPE]: OperationMetrics.errorType(Cause.fail(thrown)) }), ...shared, ...config, ignoreUrls: [...exportUrls, ...ignoreUrls] }));

const startSignal = <Provider>(signal: 'logs' | 'traces', shutdownTimeout: Duration.Input, start: () => Promise<{ readonly provider: Option.Option<Provider>; readonly shutdown: () => Promise<void> }>) => {
    const subject = `browser ${signal} telemetry`;
    const stop = ({ shutdown }: { readonly shutdown: () => Promise<void> }) => attempt(`${subject} shutdown`, shutdown).pipe(Effect.interruptible, Effect.timeoutOrElse({ duration: shutdownTimeout, orElse: () => Effect.logWarning(`${subject} shutdown timed out`) }));
    return Effect.acquireRelease(attempt(subject, start), (sdk) => sdk.pipe(Option.map(stop), Effect.transposeOption)).pipe(
        Effect.tap((sdk) => (Option.exists(sdk, ({ provider }) => Option.isNone(provider)) ? Effect.logWarning(`${subject} started no provider, its export is off`) : Effect.void)),
        Effect.map(Option.flatMap(Struct.get('provider'))),
    );
};

const claimGlobal = (api: { readonly disable: () => void }, register: () => boolean, current: () => unknown) =>
    Effect.acquireRelease(
        Effect.sync(() => (register() ? Option.some(current()) : Option.none())),
        (claimed) =>
            Effect.sync(() => {
                claimed.pipe(
                    Option.filter((registeredGlobal) => registeredGlobal === current()),
                    Option.map(() => api.disable()),
                );
            }),
    ).pipe(Effect.map(Option.isSome));

const resolveExports = Effect.fnUntraced(function* ({ baseUrl, headers, ...options }: BrowserOptions, origin: string | undefined) {
    const signals = { logs: options.logs ?? {}, traces: options.traces ?? {}, metrics: options.metrics ?? {} };
    const base = yield* UndefinedOr.match(baseUrl, { onUndefined: () => Effect.succeedNone, onDefined: (url) => parseUrl('baseUrl', url, origin) });
    const urls = yield* Effect.all(
        Record.map(signals, (config: false | ExportConfig, signal) => {
            const inherited = Option.map(base, (url) => Url.setPathname(url, `${url.pathname.replace(/(?<!\/)\/+$/v, '')}/v1/${signal}`));
            return Effect.map(config === false ? Effect.succeedNone : UndefinedOr.match(config.url, { onUndefined: () => Effect.succeed(inherited), onDefined: (url) => parseUrl(`${signal}.url`, url, origin) }), Option.map(Struct.get('href')));
        }),
    );
    return { signals, urls, mergeHeaders: (signalHeaders: Headers.Input = {}) => Headers.setAll(Headers.fromInput(headers), signalHeaders) };
});

const exportClient = (isAllowed: () => boolean, timeout?: Duration.Input) =>
    HttpClient.HttpClient.pipe(
        Effect.map((client) =>
            HttpClient.transform(timeout === undefined ? client : HttpClient.timeout(client, timeout), (response, request) => {
                const pastClose = response.pipe(
                    Effect.provideService(FetchHttpClient.RequestInit, { keepalive: true }),
                    Effect.catchReason('HttpClientError', 'TransportError', () => response),
                );
                return Effect.suspend(() => (isAllowed() ? pastClose : Effect.succeed(HttpClientResponse.fromWeb(request, new Response()))));
            }),
        ),
        Layer.effect(HttpClient.HttpClient),
        Layer.provide(FetchHttpClient.layer),
        Layer.merge(OtlpSerialization.layerProtobuf),
    );

const exportMetrics = Effect.fnUntraced(function* ({ signals, urls, mergeHeaders }: Effect.Success<ReturnType<typeof resolveExports>>, isAllowed: () => boolean, options: Effect.Effect<Pick<Parameters<typeof OtlpMetrics.make>[0], 'resource' | 'shutdownTimeout'>>) {
    const flusher = yield* OtlpExporter.Flusher;
    const { headers, timeout, fiberMetrics = true, temporality = 'delta', ...settings } = signals.metrics || {};
    const start = Effect.fnUntraced(function* (url: string) {
        const drain = yield* Deferred.make<Effect.Effect<void>>();
        yield* flusher.register(Effect.flatten(Deferred.await(drain)));
        yield* options.pipe(
            Effect.flatMap((stated) => OtlpMetrics.make({ ...settings, ...stated, temporality, url, headers: mergeHeaders(headers) })),
            Effect.provideService(OtlpExporter.Flusher, { ...flusher, register: (run) => Effect.asVoid(Deferred.succeed(drain, run)) }),
            Effect.provide(exportClient(isAllowed, timeout)),
            Effect.forkScoped({ startImmediately: true }),
        );
        return fiberMetrics ? Metric.enableRuntimeMetricsLayer : Metric.disableRuntimeMetricsLayer;
    });
    return yield* Option.match(urls.metrics, { onNone: () => Effect.succeed(Layer.empty), onSome: start });
}, Layer.unwrap);

const startWorker = Effect.fnUntraced(function* (options: BrowserOptions) {
    const { resource, consent = true, shutdownTimeout = '3 seconds' } = options;
    const consentRef = MutableRef.make(consent);
    const isAllowed = () => MutableRef.get(consentRef);
    const [exports, { flush }, onDrop] = yield* Effect.all([resolveExports(options, UndefinedOr.map(globalThis.location, Struct.get('href'))), OtlpExporter.Flusher, Effect.all({ logs: Telemetry.countDropped('logs'), traces: Telemetry.countDropped('traces') })]);
    const { signals, urls, mergeHeaders } = exports;
    const settings = (signal: 'logs' | 'traces') => {
        const { headers, batchProcessorConfig } = signals[signal] || {};
        const { scheduledDelayMillis, maxExportBatchSize, maxQueueSize } = { ...options.batchProcessorConfig, ...batchProcessorConfig };
        return Option.toArray(urls[signal]).map((url) => ({ url, resource, shutdownTimeout, maxQueueSize, maxBatchSize: maxExportBatchSize, exportInterval: scheduledDelayMillis, onDrop: onDrop[signal], headers: mergeHeaders(headers) }));
    };
    return Layer.mergeAll(
        Layer.succeed(BrowserTelemetry, {
            enable: Effect.andThen(
                Effect.when(
                    flush,
                    Effect.sync(() => !isAllowed()),
                ),
                Effect.sync(() => MutableRef.set(consentRef, true)),
            ),
            disable: Effect.sync(() => MutableRef.set(consentRef, false)),
            sessionId: Effect.succeedNone,
        }),
        exportMetrics(exports, isAllowed, Effect.succeed({ resource, shutdownTimeout })),
        ...[...settings('logs').map((config) => Logger.layer([OtlpLogger.make(config)], { mergeWithExisting: true })), ...settings('traces').map(flow(OtlpTracer.make, Layer.effect(Tracer.Tracer)))].map(Layer.provide(exportClient(isAllowed))),
    );
});

const startPage = Effect.fnUntraced(function* (page: Document, options: BrowserOptions) {
    const {
        setGlobals = true,
        instrumentations = {},
        consent = true,
        sanitizeUrl = (url: string) => Result.match(Url.fromString(url), { onSuccess: flow(withoutSecrets, Url.setSearch(''), Struct.get('href')), onFailure: () => url.split(/[#?]/v, 1).join('') }),
        flushTimeout = '2 seconds',
        shutdownTimeout = '3 seconds',
    } = options;
    const exports = yield* resolveExports(options, page.baseURI);
    const { signals, urls, mergeHeaders } = exports;
    const isActive = Record.map({ logs: signals.logs, traces: signals.traces }, (config: false | { readonly processors?: readonly unknown[] }, signal) => config !== false && (Option.isSome(urls[signal]) || (config.processors ?? []).length > 0));
    const isTraced = isActive.logs || isActive.traces;
    const startLatch = yield* Latch.make();
    const [detector, session, documents, loadedInstrumentations] = yield* Effect.all(
        [
            attempt('browser detector', () => import('@opentelemetry/browser-sdk/browser-detector').then(Struct.get('browserDetector'))),
            when(options.session !== false && (isTraced || options.session !== undefined), 'browser session', () =>
                import('@opentelemetry/browser-sdk/session').then((sdk) => {
                    const { idGenerator = sdk.createDefaultSessionIdGenerator(), store = sdk.createLocalStorageSessionStore(), maxDuration, inactivityTimeout } = { ...options.session };
                    const limits = Record.map(Record.getSomes({ maxDuration: positive(maxDuration), inactivityTimeout: positive(inactivityTimeout) }), Duration.toSeconds);
                    const manager = sdk.createSessionManager({ sessionIdGenerator: idGenerator, sessionStore: store, ...limits });
                    const provider = { getSessionId: () => (startLatch.isOpen() ? manager.getSessionId() : null) };
                    return { manager, provider, logs: [sdk.createSessionLogRecordProcessor(provider)], traces: [sdk.createSessionSpanProcessor(provider)] };
                }),
            ),
            when(options.document !== false && isTraced, 'browser document', () =>
                import('@opentelemetry/browser-sdk/document').then((sdk) => {
                    const provider = sdk.createLocationDocumentProvider({ sanitizeUrl, ...options.document });
                    return { logs: [sdk.createDocumentLogRecordProcessor(provider)], traces: [sdk.createDocumentSpanProcessor(provider)] };
                }),
            ),
            Effect.forEach(
                instrumentations === false ? [] : Record.toEntries(INSTRUMENTATIONS).filter(([key, { signal, enabled }]) => isActive[signal] && (instrumentations[key] ?? enabled) !== false),
                ([key, { signal, load }]) => {
                    const stated = instrumentations === false ? undefined : instrumentations[key];
                    const shared = { sanitizeUrl, exportUrls: Array.getSomes(Record.values(urls)) };
                    return attempt(`browser ${key} instrumentation`, () => loadInstrumentation(load, Predicate.isObject(stated) ? stated : {}, shared).then((instance) => ({ signal, instance })));
                },
                { concurrency: 'unbounded' },
            ).pipe(Effect.map(Array.getSomes)),
        ],
        { concurrency: 'unbounded' },
    );
    const resource = detectResources({ detectors: [...Option.toArray(detector), ...(options.resourceDetectors ?? [])] }).merge(resourceFromAttributes(Resource.configToAttributes(options.resource)));
    const sdkConfig = <Config extends ExportConfig & { readonly processors?: unknown[] }>({ url: _, headers, ...config }: Config, url: Option.Option<string>) => ({
        ...Struct.pick(options, ['logLevel', 'batchProcessorConfig']),
        ...config,
        setGlobals: false,
        resource,
        ...url.pipe(
            Option.map((target) => ({ url: target, headers: mergeHeaders(headers) })),
            Option.bindTo('exportConfig'),
            Option.getOrUndefined,
        ),
    });
    const contexts = [...Option.toArray(session), ...Option.toArray(documents)];
    const startLogs = isActive.logs
        ? startSignal('logs', shutdownTimeout, () =>
              import('@opentelemetry/browser-sdk/logs').then(({ startLogsSdk }) => {
                  const config = signals.logs || {};
                  const sdk = startLogsSdk({ ...sdkConfig(config, urls.logs), processors: [...contexts.flatMap(Struct.get('logs')), ...(config.processors ?? [])] });
                  return { shutdown: sdk.shutdown, provider: Option.liftPredicate(sdk.loggerProvider, (provider) => provider instanceof LoggerProvider) };
              }),
          )
        : Effect.succeedNone;
    const addresses: SpanProcessor = {
        onStart: Function.constVoid,
        onEnding: (span) => {
            [span.attributes[ATTR_URL_FULL]]
                .filter(Predicate.isString)
                .map(sanitizeUrl)
                .forEach((full) => {
                    const { pathname, search } = Result.getOrElse(Url.fromString(full), () => ({ pathname: '', search: '' }));
                    span.setAttributes(Record.filter({ [ATTR_URL_FULL]: full, [ATTR_URL_PATH]: pathname, [ATTR_URL_QUERY]: search.slice(1) }, (_, key) => key in span.attributes));
                });
        },
        onEnd: Function.constVoid,
        forceFlush: () => Promise.resolve(),
        shutdown: () => Promise.resolve(),
    };
    const startTraces = isActive.traces
        ? startSignal('traces', shutdownTimeout, () =>
              Promise.all([import('@opentelemetry/browser-sdk/traces'), import('@opentelemetry/sdk-trace')]).then(([{ startTracesSdk }, { AlwaysOnSampler, ParentBasedSampler, SamplingDecision, StackContextManager, TracerProvider }]) => {
                  const config = signals.traces || {};
                  const { sampler = new ParentBasedSampler({ root: new AlwaysOnSampler() }), contextManager = new StackContextManager() } = config;
                  const allowedSampler: typeof sampler = { shouldSample: (...span) => (startLatch.isOpen() ? sampler.shouldSample(...span) : { decision: SamplingDecision.NOT_RECORD }), toString: () => sampler.toString() };
                  const sdk = startTracesSdk({ ...sdkConfig(config, urls.traces), sampler: allowedSampler, processors: [...contexts.flatMap(Struct.get('traces')), addresses, ...(config.processors ?? [])] });
                  const tracingFields = Option.all({ tracerProvider: Option.liftPredicate(sdk.tracerProvider, (provider) => provider instanceof TracerProvider), propagator: Option.fromUndefinedOr(sdk.propagator) });
                  return { shutdown: sdk.shutdown, provider: Option.map(tracingFields, Struct.assign({ contextManager })) };
              }),
          )
        : Effect.succeedNone;
    const [loggerProvider, tracing] = yield* Effect.all([startLogs, startTraces], { concurrency: 'unbounded' });
    yield* Effect.forEach(setGlobals ? Option.toArray(loggerProvider) : [], (provider) =>
        claimGlobal(
            logs,
            () => logs.setGlobalLoggerProvider(provider),
            () => logs.getLoggerProvider(),
        ),
    );
    yield* Effect.forEach(
        setGlobals ? Option.toArray(tracing) : [],
        Effect.fnUntraced(function* ({ tracerProvider, propagator, contextManager }) {
            const current = () => trace.getTracerProvider();
            const others = [claimGlobal(propagation, () => propagation.setGlobalPropagator(propagator), current), claimGlobal(context, () => context.setGlobalContextManager(contextManager.enable()), current)];
            yield* (yield* claimGlobal(trace, () => trace.setGlobalTracerProvider(tracerProvider), current)) ? Effect.all(others) : Effect.void;
        }),
    );
    const providers = { logs: Option.toArray(loggerProvider), traces: tracing.pipe(Option.map(Struct.get('tracerProvider')), Option.toArray) };
    const deps: InstrumentationDeps = { ...Option.getOrUndefined(tracing), ...loggerProvider.pipe(Option.bindTo('loggerProvider'), Option.getOrUndefined) };
    const enabledInstrumentations = [...loadedInstrumentations.filter(({ signal }) => providers[signal].length > 0).map(Struct.get('instance')), ...(providers.logs.length + providers.traces.length > 0 ? (options.extraInstrumentations ?? []) : [])];
    Option.toArray(Option.all([session, loggerProvider])).forEach(([{ manager }, provider]) => {
        const logger = provider.getLogger(BrowserTelemetry.key);
        manager.addObserver({
            onSessionStarted: ({ id }, previous) => logger.emit({ eventName: EVENT_SESSION_START, attributes: { [ATTR_SESSION_ID]: id, ...(previous && { [ATTR_SESSION_PREVIOUS_ID]: previous.id }) } }),
            onSessionEnded: ({ id }) => logger.emit({ eventName: EVENT_SESSION_END, attributes: { [ATTR_SESSION_ID]: id } }),
        });
    });
    const toggle = (target: Instrumentation, action: 'enable' | 'disable') =>
        Effect.try({ try: () => target[action](deps), catch: (cause) => new Cause.UnknownError(cause, `browser instrumentation ${action} failed`) }).pipe(Effect.annotateLogs({ instrumentation: target.instrumentationName }), Effect.ignore({ log: 'Warn' }));
    const [services, flusher, runHandle] = yield* Effect.all([Effect.context<never>(), OtlpExporter.Flusher, FiberHandle.make()]);
    yield* Effect.forEach([...providers.logs, ...providers.traces], (provider) => flusher.register(Effect.asVoid(attempt('browser telemetry flush', () => provider.forceFlush()))), { discard: true });
    const metricsResource = Effect.promise(() => Promise.resolve(resource.waitForAsyncAttributes?.())).pipe(
        Effect.timeoutOption(flushTimeout),
        Effect.map(() => ({ resource: { attributes: resource.attributes }, shutdownTimeout })),
    );
    const run = Effect.gen(function* () {
        yield* Option.map(session, ({ manager }) => Effect.acquireRelease(attempt('browser session start', (signal) => manager.start().finally(() => (signal.aborted ? manager.shutdown() : undefined))).pipe(Effect.interruptible, Effect.timeoutOption(flushTimeout)), () => Effect.sync(() => manager.shutdown()))).pipe(
            Effect.transposeOption,
        );
        yield* Effect.acquireRelease(startLatch.open, () => startLatch.close);
        yield* Effect.forEach(enabledInstrumentations, (target) => Effect.acquireRelease(toggle(target, 'enable'), () => toggle(target, 'disable')), { discard: true });
        return yield* Effect.never;
    }).pipe(Effect.scoped);
    const start = (first: Effect.Effect<void>) =>
        FiberHandle.run(runHandle, Effect.andThen(first, run), { onlyIfMissing: true }).pipe(
            Effect.flatMap((fiber) => Effect.raceFirst(startLatch.await, Fiber.await(fiber))),
            Effect.exit,
            Effect.asVoid,
        );
    const service = { enable: start(flusher.flush), disable: FiberHandle.clear(runHandle), sessionId: Effect.sync(() => Option.flatMapNullishOr(session, ({ provider }) => provider.getSessionId())) };
    yield* consent ? start(Effect.void) : Effect.void;
    const flushHidden = () => {
        Effect.runForkWith(services)(page.visibilityState === 'hidden' ? flusher.flush : Effect.void);
    };
    yield* Effect.acquireRelease(
        Effect.sync(() => page.addEventListener('visibilitychange', flushHidden)),
        () => Effect.sync(() => page.removeEventListener('visibilitychange', flushHidden)),
    );
    return Layer.mergeAll(
        Layer.succeed(BrowserTelemetry, service),
        exportMetrics(exports, () => startLatch.isOpen(), metricsResource),
        ...providers.traces.map((provider) => Layer.provide(OtelTracer.layer, Layer.succeed(OtelTracer.OtelTracerProvider, provider))),
        ...providers.logs.map((provider) => {
            const startedLogger = OtelLogger.make.pipe(
                Effect.map((logger) =>
                    Logger.make((entry: Logger.Options<unknown>) => {
                        Array.liftPredicate(() => startLatch.isOpen())(entry).forEach(logger.log);
                    }),
                ),
                Effect.provideService(OtelLogger.OtelLoggerProvider, provider),
            );
            return Logger.layer([startedLogger], { mergeWithExisting: true });
        }),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { BrowserTelemetry };
