import { OtelLogger, OtelTracer, Resource } from '@effect/opentelemetry';
import { context, logs, propagation, trace } from '@opentelemetry/api';
import type { Instrumentation, InstrumentationDeps } from '@opentelemetry/browser-api';
import type { LogsConfig, RootConfig, TracesConfig } from '@opentelemetry/browser-sdk';
import type { LocationDocumentProviderConfig } from '@opentelemetry/browser-sdk/document';
import type { SessionIdGenerator, SessionStore } from '@opentelemetry/browser-sdk/session';
import { detectResources, resourceFromAttributes } from '@opentelemetry/resources';
import { LoggerProvider } from '@opentelemetry/sdk-logs';
import { Array, Cause, Context, Duration, Effect, Fiber, FiberHandle, Function, Latch, Layer, Logger, Metric, Option, Predicate, Record, Result, Stream, String, Struct, UndefinedOr } from 'effect';
import { FetchHttpClient, Headers, HttpClient, Url } from 'effect/http';
import { OtlpExporter, OtlpMetrics, OtlpSerialization } from 'effect/observability';
import { LogRecord } from '#/logs/record';

// --- [TYPES] ---------------------------------------------------------------------------

type Destination = NonNullable<LogsConfig['exportConfig']>;
type InstrumentationConfigs = { readonly [K in keyof typeof INSTRUMENTATIONS]?: Parameters<(typeof INSTRUMENTATIONS)[K]['load']>[0] };

interface BrowserOptions extends Pick<RootConfig, 'setGlobals' | 'logLevel' | 'batchProcessorConfig' | 'resourceDetectors'>, Partial<Parameters<typeof LogRecord.layer>[1]> {
    readonly resource: Parameters<typeof Resource.configToAttributes>[0];
    readonly baseUrl?: string | undefined;
    readonly headers?: Record.ReadonlyRecord<string, string> | undefined;
    readonly enabled?: boolean | undefined;
    readonly logs?: false | (Destination & Pick<LogsConfig, 'batchProcessorConfig' | 'logRecordLimits' | 'processors'>) | undefined;
    readonly traces?: false | (Destination & Pick<TracesConfig, 'batchProcessorConfig' | 'spanLimits' | 'processors' | 'sampler' | 'propagators' | 'contextManager'>) | undefined;
    readonly metrics?: false | (Destination & Omit<Parameters<typeof OtlpMetrics.layer>[0], 'resource' | 'url' | 'headers' | 'shutdownTimeout'> & { readonly timeout?: Duration.Input | undefined; readonly fiberMetrics?: boolean | undefined }) | undefined;
    readonly session?: false | { readonly maxDuration?: Duration.Input | undefined; readonly inactivityTimeout?: Duration.Input | undefined; readonly store?: SessionStore | undefined; readonly idGenerator?: SessionIdGenerator | undefined } | undefined;
    readonly document?: false | LocationDocumentProviderConfig | undefined;
    readonly instrumentations?: false | InstrumentationConfigs | undefined;
    readonly extraInstrumentations?: readonly Instrumentation[] | undefined;
    readonly flushTimeout?: Duration.Input | undefined;
    readonly shutdownTimeout?: Duration.Input | undefined;
}

class BrowserTelemetry extends Context.Service<BrowserTelemetry, { readonly enable: Effect.Effect<void>; readonly disable: Effect.Effect<void>; readonly flush: Effect.Effect<void>; readonly sessionId: Effect.Effect<Option.Option<string>> }>()('@rasm/telemetry/browser/BrowserTelemetry') {
    static readonly layer = (options: BrowserOptions): Layer.Layer<BrowserTelemetry> =>
        Effect.suspend(() => UndefinedOr.match(globalThis.document, { onUndefined: () => Effect.succeed(Layer.succeed(BrowserTelemetry, { enable: Effect.void, disable: Effect.void, flush: Effect.void, sessionId: Effect.succeedNone })), onDefined: (page) => startTelemetry(page, options) })).pipe(
            Layer.unwrap,
            (exporters) => LogRecord.layer(exporters, { ...options, sinks: options.sinks ?? [Logger.consolePrettyBrowser()] }),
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

const parseUrl = Effect.fnUntraced(function* (raw: string, page: Document) {
    const url = Option.liftPredicate(raw.trim(), String.isNonEmpty).pipe(
        Option.flatMap((address) => Result.getSuccess(Url.fromString(address, page.baseURI))),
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

const startTelemetry = Effect.fnUntraced(function* (page: Document, { headers, setGlobals = true, instrumentations = {}, flushTimeout = '2 seconds', shutdownTimeout = '3 seconds', ...options }: BrowserOptions) {
    const signals = { logs: options.logs ?? {}, traces: options.traces ?? {}, metrics: options.metrics ?? {} };
    const base = yield* UndefinedOr.match(options.baseUrl, { onUndefined: () => Effect.succeedNone, onDefined: (url) => parseUrl(url, page) });
    const urls = yield* Effect.all(
        Record.map(signals, (config: false | Destination, signal) => {
            const inherited = Option.map(base, (url) => Url.setPathname(url, `${url.pathname.replace(/(?<!\/)\/+$/v, '')}/v1/${signal}`));
            return Effect.map(config === false ? Effect.succeedNone : UndefinedOr.match(config.url, { onUndefined: () => Effect.succeed(inherited), onDefined: (url) => parseUrl(url, page) }), Option.map(Struct.get('href')));
        }),
    );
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
    const mergeHeaders = (own: Headers.Input = {}) => Headers.setAll(Headers.fromInput(headers), own);
    const describe = <Config extends Destination & { readonly processors?: unknown[] }>({ url: _, headers: own, ...config }: Config, url: Option.Option<string>) => ({
        ...Struct.pick(options, ['logLevel', 'batchProcessorConfig']),
        ...config,
        setGlobals: false,
        resource,
        ...url.pipe(
            Option.map((target) => ({ url: target, headers: mergeHeaders(own) })),
            Option.bindTo('exportConfig'),
            Option.getOrUndefined,
        ),
    });
    const contexts = [...Option.toArray(session), ...Option.toArray(documents)];
    const [loggerProvider, tracing] = yield* Effect.all(
        [
            startSignal('logs', loggerConfig, shutdownTimeout, (config) =>
                import('@opentelemetry/browser-sdk/logs').then(({ startLogsSdk }) => {
                    const sdk = startLogsSdk({ ...describe(config, urls.logs), processors: [...contexts.flatMap(Struct.get('logs')), ...(config.processors ?? [])] });
                    return { shutdown: sdk.shutdown, provider: Option.liftPredicate(sdk.loggerProvider, (provider) => provider instanceof LoggerProvider) };
                }),
            ),
            startSignal('traces', tracerConfig, shutdownTimeout, (config) =>
                Promise.all([import('@opentelemetry/browser-sdk/traces'), import('@opentelemetry/sdk-trace')]).then(([{ startTracesSdk }, { StackContextManager, TracerProvider }]) => {
                    const sdk = startTracesSdk({ ...describe(config, urls.traces), processors: [...contexts.flatMap(Struct.get('traces')), ...(config.processors ?? [])] });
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
    const metrics = yield* Option.map(
        urls.metrics,
        Effect.fnUntraced(function* (url) {
            const { headers: own, timeout, fiberMetrics = true, ...settings } = signals.metrics || {};
            const http = Effect.serviceOption(HttpClient.HttpClient).pipe(Effect.map(Option.match({ onNone: () => FetchHttpClient.layer, onSome: Layer.succeed(HttpClient.HttpClient) })), Layer.unwrap);
            const client = timeout === undefined ? http : HttpClient.HttpClient.pipe(Effect.map(HttpClient.timeout(timeout)), Layer.effect(HttpClient.HttpClient), Layer.provide(http));
            yield* Effect.promise(() => Promise.resolve(resource.waitForAsyncAttributes?.())).pipe(Effect.timeoutOption(flushTimeout));
            return yield* OtlpMetrics.layer({ ...settings, url, headers: mergeHeaders(own), resource: { attributes: resource.attributes }, shutdownTimeout }).pipe(
                Layer.provide([client, OtlpSerialization.layerProtobuf]),
                Layer.merge(fiberMetrics ? Metric.enableRuntimeMetricsLayer : Metric.disableRuntimeMetricsLayer),
                Layer.build,
            );
        }),
    ).pipe(Effect.transposeOption);
    const providers = { logs: Option.toArray(loggerProvider), traces: tracing.pipe(Option.map(Struct.get('tracerProvider')), Option.toArray) };
    const deps: InstrumentationDeps = { ...Option.getOrUndefined(tracing), ...loggerProvider.pipe(Option.bindTo('loggerProvider'), Option.getOrUndefined) };
    const enabled = [...loaded.filter(({ signal }) => providers[signal].length > 0).map(Struct.get('instance')), ...(providers.logs.length + providers.traces.length > 0 ? (options.extraInstrumentations ?? []) : [])];
    const toggle = (target: Instrumentation, action: 'enable' | 'disable') =>
        Effect.try({ try: () => target[action](deps), catch: (cause) => new Cause.UnknownError(cause, `browser instrumentation ${action} failed`) }).pipe(Effect.annotateLogs({ instrumentation: target.instrumentationName }), Effect.ignore({ log: 'Warn' }));
    const [scope, running] = yield* Effect.all([Effect.scope, FiberHandle.make()]);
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
        flush: Effect.all([...[...providers.logs, ...providers.traces].map((provider) => attempt('browser telemetry flush', () => provider.forceFlush())), ...Option.toArray(metrics).map((built) => Context.get(built, OtlpExporter.Flusher).flush)], { concurrency: 'unbounded', discard: true }).pipe(
            Effect.timeoutOption(flushTimeout),
            Effect.when(Effect.sync(() => scope.state._tag !== 'Closed')),
            Effect.asVoid,
        ),
        sessionId: Effect.sync(() => Option.flatMapNullishOr(session, ({ provider }) => provider.getSessionId())),
    };
    yield* options.enabled === false ? Effect.void : service.enable;
    yield* Stream.fromEventListener(page, 'visibilitychange', { bufferSize: 1 }).pipe(
        Stream.runForEach(() => (page.visibilityState === 'hidden' ? service.flush : Effect.void)),
        Effect.forkScoped({ startImmediately: true }),
    );
    return Layer.mergeAll(
        Layer.succeed(BrowserTelemetry, service),
        ...providers.traces.map((provider) => Layer.provide(OtelTracer.layer, Layer.succeed(OtelTracer.OtelTracerProvider, provider))),
        ...providers.logs.map((provider) => Layer.provide(OtelLogger.layer({}), Layer.succeed(OtelLogger.OtelLoggerProvider, provider))),
        ...Option.toArray(metrics).map(Layer.succeedContext),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { BrowserTelemetry };
