import { OtelLogger, OtelTracer, Resource } from '@effect/opentelemetry';
import { context, logs, propagation, trace } from '@opentelemetry/api';
import type { Instrumentation, InstrumentationDeps } from '@opentelemetry/browser-api';
import type { LogsConfig, RootConfig, TracesConfig } from '@opentelemetry/browser-sdk';
import type { LocationDocumentProviderConfig } from '@opentelemetry/browser-sdk/document';
import type { SessionIdGenerator, SessionStore } from '@opentelemetry/browser-sdk/session';
import { detectResources, resourceFromAttributes } from '@opentelemetry/resources';
import { LoggerProvider } from '@opentelemetry/sdk-logs';
import { Array, Cause, Context, Duration, Effect, Fiber, FiberHandle, Function, Latch, Layer, Logger, Metric, MutableRef, Option, Predicate, Record, Result, Stream, String, Struct, UndefinedOr } from 'effect';
import { FetchHttpClient, Headers, HttpClient, HttpClientResponse, Url } from 'effect/http';
import { OtlpExporter, OtlpLogger, OtlpMetrics, OtlpSerialization, OtlpTracer } from 'effect/observability';
import { LogRecord } from '#/logs/record';

// --- [TYPES] ---------------------------------------------------------------------------

type ExportConfig = NonNullable<LogsConfig['exportConfig']>;
type InstrumentationConfigs = { readonly [K in keyof typeof INSTRUMENTATIONS]?: Parameters<(typeof INSTRUMENTATIONS)[K]['load']>[0] };

interface BrowserOptions extends Pick<RootConfig, 'setGlobals' | 'logLevel' | 'batchProcessorConfig' | 'resourceDetectors'>, Partial<Parameters<typeof LogRecord.layer>[1]> {
    readonly resource: Parameters<typeof Resource.configToAttributes>[0];
    readonly baseUrl?: string | undefined;
    readonly headers?: Record.ReadonlyRecord<string, string> | undefined;
    readonly consent?: boolean | undefined;
    readonly logs?: false | (ExportConfig & Pick<LogsConfig, 'batchProcessorConfig' | 'logRecordLimits' | 'processors'>) | undefined;
    readonly traces?: false | (ExportConfig & Pick<TracesConfig, 'batchProcessorConfig' | 'spanLimits' | 'processors' | 'sampler' | 'propagators' | 'contextManager'>) | undefined;
    readonly metrics?: false | (ExportConfig & Omit<Parameters<typeof OtlpMetrics.layer>[0], 'resource' | 'url' | 'headers' | 'shutdownTimeout'> & { readonly timeout?: Duration.Input | undefined; readonly fiberMetrics?: boolean | undefined }) | undefined;
    readonly session?: false | { readonly maxDuration?: Duration.Input | undefined; readonly inactivityTimeout?: Duration.Input | undefined; readonly store?: SessionStore | undefined; readonly idGenerator?: SessionIdGenerator | undefined } | undefined;
    readonly document?: false | LocationDocumentProviderConfig | undefined;
    readonly instrumentations?: false | InstrumentationConfigs | undefined;
    readonly extraInstrumentations?: readonly Instrumentation[] | undefined;
    readonly flushTimeout?: Duration.Input | undefined;
    readonly shutdownTimeout?: Duration.Input | undefined;
}

class BrowserTelemetry extends Context.Service<BrowserTelemetry, { readonly enable: Effect.Effect<void>; readonly disable: Effect.Effect<void>; readonly sessionId: Effect.Effect<Option.Option<string>> }>()('@rasm/telemetry/telemetry.browser/BrowserTelemetry') {
    static readonly layer = (options: BrowserOptions): Layer.Layer<BrowserTelemetry | OtlpExporter.Flusher> =>
        Effect.suspend(() => UndefinedOr.match(globalThis.document, { onUndefined: () => startWorker(options), onDefined: (page) => startPage(page, options) })).pipe(
            Layer.unwrap,
            (exporters) => LogRecord.layer(exporters, { ...options, loggers: options.loggers ?? [Logger.consolePrettyBrowser()] }),
            Layer.provideMerge(OtlpExporter.layerFlusher),
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const attempt = <A>(subject: string, run: (signal: AbortSignal) => Promise<A>) => Effect.tryPromise({ try: run, catch: (cause) => new Cause.UnknownError(cause, `${subject} failed`) }).pipe(Effect.tapError(Effect.logWarning), Effect.option);

const attemptWith = <Config, A>(config: Option.Option<Config>, subject: string, run: (config: Config) => Promise<A>) =>
    config.pipe(
        Option.map((settings) => attempt(subject, () => run(settings))),
        Effect.transposeOption,
        Effect.map(Option.flatten),
    );

const parseUrl = Effect.fnUntraced(function* (raw: string, origin: string | undefined) {
    const url = Option.liftPredicate(raw.trim(), String.isNonEmpty).pipe(
        Option.flatMap((address) => Result.getSuccess(Url.fromString(address, origin))),
        Option.filter(({ protocol }) => ['http:', 'https:'].includes(protocol)),
    );
    yield* Option.isNone(url) ? Effect.logWarning('invalid browser OTLP address').pipe(Effect.annotateLogs({ url: raw })) : Effect.void;
    return url;
});

const activeSignal = <Config extends { readonly processors?: readonly unknown[] }>(config: false | Config, url: Option.Option<string>) => Option.liftPredicate(config, (value) => value !== false).pipe(Option.filter(({ processors = [] }) => Option.isSome(url) || Array.isReadonlyArrayNonEmpty(processors)));

const instrumentation = <Module, Config extends object>(row: {
    readonly signal: 'logs' | 'traces';
    readonly enabled: boolean;
    readonly load: () => Promise<Module>;
    readonly pick: (module: Module) => new (config?: Config) => Instrumentation;
    readonly configure?: (config: NoInfer<Config> | undefined, exportUrls: readonly string[]) => NoInfer<Config>;
}) => ({
    ...Struct.pick(row, ['signal', 'enabled']),
    load: (config: boolean | Config | undefined, exportUrls: readonly string[]) =>
        row.load().then((module) => {
            const settings = Predicate.isObject(config) ? config : undefined;
            return new (row.pick(module))(row.configure?.(settings, exportUrls) ?? settings);
        }),
});

const ignoreExports = <Config extends { ignoreUrls?: (string | RegExp)[] }>(config: Config | undefined, exportUrls: readonly string[]) => ({ ...config, ignoreUrls: [...exportUrls, ...(config?.ignoreUrls ?? [])] });

const INSTRUMENTATIONS = {
    webVitals: instrumentation({ signal: 'logs', enabled: true, load: () => import('@opentelemetry/browser-instrumentation/experimental/web-vitals'), pick: Struct.get('WebVitalsInstrumentation') }),
    errors: instrumentation({ signal: 'logs', enabled: true, load: () => import('@opentelemetry/browser-instrumentation/experimental/errors'), pick: Struct.get('ErrorsInstrumentation') }),
    fetch: instrumentation({ signal: 'traces', enabled: true, load: () => import('@opentelemetry/browser-instrumentation/experimental/fetch'), pick: Struct.get('FetchInstrumentation'), configure: ignoreExports }),
    xhr: instrumentation({ signal: 'traces', enabled: false, load: () => import('@opentelemetry/browser-instrumentation/experimental/xhr'), pick: Struct.get('XhrInstrumentation'), configure: ignoreExports }),
    documentLoad: instrumentation({ signal: 'traces', enabled: true, load: () => import('@opentelemetry/browser-instrumentation/experimental/document-load'), pick: Struct.get('DocumentLoadInstrumentation') }),
    navigation: instrumentation({ signal: 'logs', enabled: true, load: () => import('@opentelemetry/browser-instrumentation/experimental/navigation'), pick: Struct.get('NavigationInstrumentation') }),
    navigationTiming: instrumentation({ signal: 'logs', enabled: false, load: () => import('@opentelemetry/browser-instrumentation/experimental/navigation-timing'), pick: Struct.get('NavigationTimingInstrumentation') }),
    resourceTiming: instrumentation({ signal: 'logs', enabled: false, load: () => import('@opentelemetry/browser-instrumentation/experimental/resource-timing'), pick: Struct.get('ResourceTimingInstrumentation'), configure: ignoreExports }),
    elementTiming: instrumentation({ signal: 'logs', enabled: false, load: () => import('@opentelemetry/browser-instrumentation/experimental/element-timing'), pick: Struct.get('ElementTimingInstrumentation') }),
    userAction: instrumentation({ signal: 'logs', enabled: false, load: () => import('@opentelemetry/browser-instrumentation/experimental/user-action'), pick: Struct.get('UserActionInstrumentation') }),
    longAnimationFrame: instrumentation({ signal: 'logs', enabled: false, load: () => import('@opentelemetry/browser-instrumentation/experimental/long-animation-frame'), pick: Struct.get('LongAnimationFrameInstrumentation') }),
    console: instrumentation({ signal: 'logs', enabled: false, load: () => import('@opentelemetry/browser-instrumentation/experimental/console'), pick: Struct.get('ConsoleInstrumentation') }),
};

const startSignal = <Config, Provider>(signal: 'logs' | 'traces', config: Option.Option<Config>, shutdownTimeout: Duration.Input, start: (config: Config) => Promise<{ readonly provider: Option.Option<Provider>; readonly shutdown: () => Promise<void> }>) => {
    const subject = `browser ${signal} telemetry`;
    return Effect.acquireRelease(
        attemptWith(config, subject, start),
        Option.match({ onNone: () => Effect.void, onSome: ({ shutdown }) => attempt(`${subject} shutdown`, shutdown).pipe(Effect.interruptible, Effect.timeoutOrElse({ duration: shutdownTimeout, orElse: () => Effect.logWarning(`${subject} shutdown timed out`) })) }),
    ).pipe(Effect.map(Option.flatMap(Struct.get('provider'))));
};

const registerGlobal = (register: () => boolean, current: () => unknown, unregister: () => void) =>
    Effect.acquireRelease(
        Effect.sync(() => (register() ? Option.some(current()) : Option.none())),
        Option.match({ onNone: () => Effect.void, onSome: (held) => Effect.sync(unregister).pipe(Effect.when(Effect.sync(() => current() === held))) }),
    ).pipe(Effect.map(Option.isSome));

const resolveExports = Effect.fnUntraced(function* ({ baseUrl, headers, ...options }: BrowserOptions, origin: string | undefined) {
    const signals = { logs: options.logs ?? {}, traces: options.traces ?? {}, metrics: options.metrics ?? {} };
    const base = yield* UndefinedOr.match(baseUrl, { onUndefined: () => Effect.succeedNone, onDefined: (url) => parseUrl(url, origin) });
    const urls = yield* Effect.all(
        Record.map(signals, (config: false | ExportConfig, signal) => {
            const inherited = Option.map(base, (url) => Url.setPathname(url, `${url.pathname.replace(/(?<!\/)\/+$/v, '')}/v1/${signal}`));
            return Effect.map(config === false ? Effect.succeedNone : UndefinedOr.match(config.url, { onUndefined: () => Effect.succeed(inherited), onDefined: (url) => parseUrl(url, origin) }), Option.map(Struct.get('href')));
        }),
    );
    return { signals, urls, mergeHeaders: (own: Headers.Input = {}) => Headers.setAll(Headers.fromInput(headers), own) };
});

const allowedClient = (isAllowed: () => boolean, timeout?: Duration.Input) =>
    HttpClient.HttpClient.pipe(
        Effect.map((client) => HttpClient.transform(timeout === undefined ? client : HttpClient.timeout(client, timeout), (response, request) => Effect.suspend(() => (isAllowed() ? response : Effect.succeed(HttpClientResponse.fromWeb(request, new Response())))))),
        Layer.effect(HttpClient.HttpClient),
        Layer.provide(FetchHttpClient.layer),
        Layer.merge(OtlpSerialization.layerProtobuf),
    );

const exportMetrics = ({ signals, urls, mergeHeaders }: Effect.Success<ReturnType<typeof resolveExports>>, isAllowed: () => boolean, options: Pick<Parameters<typeof OtlpMetrics.layer>[0], 'resource' | 'shutdownTimeout'>) =>
    Option.toArray(urls.metrics).map((url) => {
        const { headers, timeout, fiberMetrics = true, ...settings } = signals.metrics || {};
        return OtlpMetrics.layer({ ...settings, ...options, url, headers: mergeHeaders(headers) }).pipe(Layer.provide(allowedClient(isAllowed, timeout)), Layer.merge(fiberMetrics ? Metric.enableRuntimeMetricsLayer : Metric.disableRuntimeMetricsLayer));
    });

const startWorker = Effect.fnUntraced(function* (options: BrowserOptions) {
    const { resource, consent = true, shutdownTimeout = '3 seconds' } = options;
    const allowed = MutableRef.make(consent);
    const isAllowed = () => MutableRef.get(allowed);
    const exports = yield* resolveExports(options, UndefinedOr.map(globalThis.location, Struct.get('href')));
    const { signals, urls, mergeHeaders } = exports;
    const settings = (signal: 'logs' | 'traces') => {
        const { headers } = signals[signal] || {};
        return Option.toArray(urls[signal]).map((url) => ({ url, resource, shutdownTimeout, headers: mergeHeaders(headers) }));
    };
    return Layer.mergeAll(
        Layer.succeed(BrowserTelemetry, { enable: Effect.sync(() => MutableRef.set(allowed, true)), disable: Effect.sync(() => MutableRef.set(allowed, false)), sessionId: Effect.succeedNone }),
        ...exportMetrics(exports, isAllowed, { resource, shutdownTimeout }),
        ...[...settings('logs').map((config) => OtlpLogger.layer({ ...config, mergeWithExisting: true })), ...settings('traces').map(OtlpTracer.layer)].map(Layer.provide(allowedClient(isAllowed))),
    );
});

const startPage = Effect.fnUntraced(function* (page: Document, options: BrowserOptions) {
    const { setGlobals = true, instrumentations = {}, consent = true, flushTimeout = '2 seconds', shutdownTimeout = '3 seconds' } = options;
    const exports = yield* resolveExports(options, page.baseURI);
    const { signals, urls, mergeHeaders } = exports;
    const loggerConfig = activeSignal(signals.logs, urls.logs);
    const tracerConfig = activeSignal(signals.traces, urls.traces);
    const isActive = { logs: Option.isSome(loggerConfig), traces: Option.isSome(tracerConfig) };
    const isTraced = isActive.logs || isActive.traces;
    const started = yield* Latch.make();
    const [detector, session, documents, loaded] = yield* Effect.all(
        [
            attempt('browser detector', () => import('@opentelemetry/browser-sdk/browser-detector').then(({ browserDetector }) => browserDetector)),
            attemptWith(isTraced || options.session !== undefined ? Option.liftPredicate(options.session, (value) => value !== false) : Option.none(), 'browser session', (config) =>
                import('@opentelemetry/browser-sdk/session').then((sdk) => {
                    const manager = sdk.createSessionManager({
                        sessionIdGenerator: config?.idGenerator ?? sdk.createDefaultSessionIdGenerator(),
                        sessionStore: config?.store ?? sdk.createLocalStorageSessionStore(),
                        ...Record.map(Record.getSomes({ maxDuration: Option.fromUndefinedOr(config?.maxDuration), inactivityTimeout: Option.fromUndefinedOr(config?.inactivityTimeout) }), Duration.toSeconds),
                    });
                    const provider = { getSessionId: () => (started.isOpen() ? manager.getSessionId() : null) };
                    return { manager, provider, logs: [sdk.createSessionLogRecordProcessor(provider)], traces: [sdk.createSessionSpanProcessor(provider)] };
                }),
            ),
            attemptWith(isTraced ? Option.liftPredicate(options.document, (value) => value !== false) : Option.none(), 'browser document', (config) =>
                import('@opentelemetry/browser-sdk/document').then((sdk) => {
                    const provider = sdk.createLocationDocumentProvider(config);
                    return { logs: [sdk.createDocumentLogRecordProcessor(provider)], traces: [sdk.createDocumentSpanProcessor(provider)] };
                }),
            ),
            Effect.filterMapEffect(
                instrumentations === false ? [] : Struct.keys(INSTRUMENTATIONS).filter((key) => isActive[INSTRUMENTATIONS[key].signal] && (instrumentations[key] ?? INSTRUMENTATIONS[key].enabled) !== false),
                <K extends keyof typeof INSTRUMENTATIONS>(key: K) => {
                    const rows: { readonly [P in keyof typeof INSTRUMENTATIONS]: { readonly signal: 'logs' | 'traces'; readonly load: (config: InstrumentationConfigs[P], exportUrls: readonly string[]) => Promise<Instrumentation> } } = INSTRUMENTATIONS;
                    const { signal, load } = rows[key];
                    return attempt(`browser ${key} instrumentation`, () => load(instrumentations === false ? undefined : instrumentations[key], Array.getSomes(Record.values(urls))).then((instance) => ({ signal, instance }))).pipe(Effect.map(Result.fromOption(Function.constVoid)));
                },
                { concurrency: 'unbounded' },
            ),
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
    const [loggerProvider, tracing] = yield* Effect.all(
        [
            startSignal('logs', loggerConfig, shutdownTimeout, (config) =>
                import('@opentelemetry/browser-sdk/logs').then(({ startLogsSdk }) => {
                    const sdk = startLogsSdk({ ...sdkConfig(config, urls.logs), processors: [...contexts.flatMap(Struct.get('logs')), ...(config.processors ?? [])] });
                    return { shutdown: sdk.shutdown, provider: Option.liftPredicate(sdk.loggerProvider, (provider) => provider instanceof LoggerProvider) };
                }),
            ),
            startSignal('traces', tracerConfig, shutdownTimeout, (config) =>
                Promise.all([import('@opentelemetry/browser-sdk/traces'), import('@opentelemetry/sdk-trace')]).then(([{ startTracesSdk }, { AlwaysOnSampler, ParentBasedSampler, SamplingDecision, StackContextManager, TracerProvider }]) => {
                    const { sampler = new ParentBasedSampler({ root: new AlwaysOnSampler() }) } = config;
                    const allowedSampler: typeof sampler = { shouldSample: (...span) => (started.isOpen() ? sampler.shouldSample(...span) : { decision: SamplingDecision.NOT_RECORD }), toString: () => sampler.toString() };
                    const sdk = startTracesSdk({ ...sdkConfig(config, urls.traces), sampler: allowedSampler, processors: [...contexts.flatMap(Struct.get('traces')), ...(config.processors ?? [])] });
                    return {
                        shutdown: sdk.shutdown,
                        provider: Option.all({ tracerProvider: Option.liftPredicate(sdk.tracerProvider, (provider) => provider instanceof TracerProvider), propagator: Option.fromUndefinedOr(sdk.propagator) }).pipe(Option.map((held) => ({ ...held, contextManager: config.contextManager ?? new StackContextManager() }))),
                    };
                }),
            ),
        ],
        { concurrency: 'unbounded' },
    );
    yield* Option.match(setGlobals ? loggerProvider : Option.none(), {
        onNone: () => Effect.void,
        onSome: (provider) =>
            registerGlobal(
                () => logs.setGlobalLoggerProvider(provider),
                () => logs.getLoggerProvider(),
                () => logs.disable(),
            ),
    });
    yield* Option.match(setGlobals ? tracing : Option.none(), {
        onNone: () => Effect.void,
        onSome: Effect.fnUntraced(function* ({ tracerProvider, propagator, contextManager }) {
            const current = () => trace.getTracerProvider();
            const isRegistered = yield* registerGlobal(
                () => trace.setGlobalTracerProvider(tracerProvider),
                current,
                () => trace.disable(),
            );
            yield* isRegistered
                ? Effect.andThen(
                      registerGlobal(
                          () => propagation.setGlobalPropagator(propagator),
                          current,
                          () => propagation.disable(),
                      ),
                      registerGlobal(
                          () => context.setGlobalContextManager(contextManager.enable()),
                          current,
                          () => context.disable(),
                      ),
                  )
                : Effect.void;
        }),
    });
    const providers = { logs: Option.toArray(loggerProvider), traces: tracing.pipe(Option.map(Struct.get('tracerProvider')), Option.toArray) };
    const deps: InstrumentationDeps = { ...Option.getOrUndefined(tracing), ...loggerProvider.pipe(Option.bindTo('loggerProvider'), Option.getOrUndefined) };
    const enabled = [...loaded.filter(({ signal }) => providers[signal].length > 0).map(Struct.get('instance')), ...(providers.logs.length + providers.traces.length > 0 ? (options.extraInstrumentations ?? []) : [])];
    const toggle = (target: Instrumentation, action: 'enable' | 'disable') =>
        Effect.try({ try: () => target[action](deps), catch: (cause) => new Cause.UnknownError(cause, `browser instrumentation ${action} failed`) }).pipe(Effect.annotateLogs({ instrumentation: target.instrumentationName }), Effect.ignore({ log: 'Warn' }));
    const [flusher, running] = yield* Effect.all([OtlpExporter.Flusher, FiberHandle.make()]);
    yield* Effect.forEach([...providers.logs, ...providers.traces], (provider) => flusher.register(Effect.asVoid(attempt('browser telemetry flush', () => provider.forceFlush()))), { discard: true });
    yield* Option.isSome(urls.metrics) ? Effect.promise(() => Promise.resolve(resource.waitForAsyncAttributes?.())).pipe(Effect.timeoutOption(flushTimeout)) : Effect.void;
    const run = Effect.gen(function* () {
        yield* Option.map(session, ({ manager }) => Effect.acquireRelease(attempt('browser session start', (signal) => manager.start().finally(() => (signal.aborted ? manager.shutdown() : undefined))).pipe(Effect.interruptible, Effect.timeoutOption(flushTimeout)), () => Effect.sync(() => manager.shutdown()))).pipe(
            Effect.transposeOption,
        );
        yield* Effect.acquireRelease(started.open, () => started.close);
        yield* Effect.forEach(enabled, (target) => Effect.acquireRelease(toggle(target, 'enable'), () => toggle(target, 'disable')), { discard: true });
        return yield* Effect.never;
    }).pipe(Effect.scoped);
    const service = {
        enable: FiberHandle.run(running, run, { onlyIfMissing: true }).pipe(
            Effect.flatMap((fiber) => Effect.raceFirst(started.await, Fiber.await(fiber))),
            Effect.exit,
            Effect.asVoid,
        ),
        disable: FiberHandle.clear(running),
        sessionId: Effect.sync(() => Option.flatMapNullishOr(session, ({ provider }) => provider.getSessionId())),
    };
    yield* consent ? service.enable : Effect.void;
    yield* Stream.fromEventListener(page, 'visibilitychange', { bufferSize: 1 }).pipe(
        Stream.runForEach(() => (page.visibilityState === 'hidden' ? Effect.timeoutOption(flusher.flush, flushTimeout) : Effect.void)),
        Effect.forkScoped({ startImmediately: true }),
    );
    return Layer.mergeAll(
        Layer.succeed(BrowserTelemetry, service),
        ...exportMetrics(exports, () => started.isOpen(), { resource: { attributes: resource.attributes }, shutdownTimeout }),
        ...providers.traces.map((provider) => Layer.provide(OtelTracer.layer, Layer.succeed(OtelTracer.OtelTracerProvider, provider))),
        ...providers.logs.map((provider) => {
            const allowed = OtelLogger.make.pipe(
                Effect.map((logger) =>
                    Logger.make((entry: Logger.Options<unknown>) => {
                        Array.liftPredicate(() => started.isOpen())(entry).forEach(logger.log);
                    }),
                ),
                Effect.provideService(OtelLogger.OtelLoggerProvider, provider),
            );
            return Logger.layer([allowed], { mergeWithExisting: true });
        }),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { BrowserTelemetry };
