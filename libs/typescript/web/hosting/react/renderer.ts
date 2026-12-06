import { Array, Cache, Cause, Context, Duration, Effect, Exit, Fiber, FileSystem, Function, Layer, Option, Path, Result, Schema, Scope, Stream, String, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { type Cookies, Headers, HttpServerRequest, HttpServerResponse, HttpStatus } from 'effect/http';
import { type DefaultTreeAdapterTypes, defaultTreeAdapter, parse, serialize } from 'parse5';
import type { BootstrapScriptDescriptor, RenderToReadableStreamOptions } from 'react-dom/server';
import { HostingError } from '#/error';
import { Security } from '#/http/security';
import type { Page } from '#/react/page';

// --- [TYPES] ---------------------------------------------------------------------------

interface RendererConfig {
    readonly readTemplate: (path: string) => Effect.Effect<string, HostingError>;
    readonly cache?: boolean;
    readonly mode?: 'stream' | 'allReady';
    readonly awaitAllReady?: (request: HttpServerRequest.HttpServerRequest) => boolean;
    readonly abortTimeout?: Duration.Input;
    readonly security?: Parameters<typeof Security.buildHeaders>[0];
}
interface RenderOptions extends Readonly<Pick<RenderToReadableStreamOptions, 'identifierPrefix' | 'progressiveChunkSize' | 'onError'>> {
    readonly status?: number;
    readonly headers?: Headers.Input;
    readonly cookies?: Cookies.Cookies;
    readonly template?: string;
    readonly mode?: RendererConfig['mode'];
    readonly timeout?: Duration.Input;
    readonly csp?: Parameters<typeof Security.csp.serialize>[0];
    readonly cspReportOnly?: Parameters<typeof Security.csp.serialize>[0];
    readonly styleNonce?: boolean;
    readonly security?: Parameters<typeof Security.buildHeaders>[0];
    readonly lang?: string;
    readonly dir?: typeof Page.Direction.Type;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const NON_EXECUTABLE_SCRIPT_TYPES: ReadonlySet<string> = new Set(['application/json', 'application/ld+json']);

// --- [SERVICES] ------------------------------------------------------------------------

class Renderer extends Context.Service<Renderer>()('@rasm/web-hosting/react/renderer', {
    make: Effect.fnUntraced(function* ({ readTemplate, cache = true, mode = 'stream', awaitAllReady, abortTimeout = Duration.seconds(10), security }: RendererConfig) {
        const load = (path: string) => readTemplate(path).pipe(Effect.flatMap((source) => parseShell(path, source)));
        const cached = cache
            ? yield* Cache.makeWith(load, {
                  capacity: 32,
                  timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero),
              })
            : undefined;
        return {
            shell: cached === undefined ? load : (path: string) => Cache.get(cached, path),
            defaults: { mode, awaitAllReady, abortTimeout: Duration.fromInputUnsafe(abortTimeout), security },
        };
    }),
}) {
    // --- [LAYERS]

    static readonly layer = (config: RendererConfig) => Layer.effect(Renderer, Renderer.make(config));
    static readonly fromFileSystem = (root: string, options?: Omit<RendererConfig, 'readTemplate'>) =>
        Layer.effect(
            Renderer,
            Effect.gen(function* () {
                const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
                const resolvedRoot = path.resolve(root);
                return yield* Renderer.make({
                    ...options,
                    readTemplate: (templatePath) => {
                        const stripped = String.replace(/^\/+/u, '')(templatePath);
                        const normalized = stripped === '' || stripped.endsWith('/') ? `${stripped}index.html` : stripped;
                        return Effect.fromOption(path.resolveWithin(resolvedRoot, normalized), HostingError.of({ _tag: 'TemplateUnavailable' }, templatePath)).pipe(Effect.flatMap(fs.readFileString), Effect.catchTag('PlatformError', HostingError.of({ _tag: 'TemplateUnavailable' }, templatePath)));
                    },
                });
            }),
        );
    static readonly fromFetcher = (assets: { readonly fetch: (request: Request) => Promise<Response> }, options?: Omit<RendererConfig, 'readTemplate'>) =>
        Renderer.layer({
            ...options,
            readTemplate: Effect.fnUntraced(function* (path: string) {
                const response = yield* Effect.tryPromise({
                    try: (signal) => assets.fetch(new Request(new URL(path, 'http://localhost'), { signal })),
                    catch: HostingError.of({ _tag: 'TemplateUnavailable' }, path),
                });
                if (!response.ok) {
                    yield* Effect.promise(() => response.body?.cancel().catch(Function.constVoid) ?? Promise.resolve());
                    return yield* HostingError.of({ _tag: 'TemplateUnavailable', status: response.status }, path)();
                }
                return yield* Effect.tryPromise({
                    try: () => response.text(),
                    catch: HostingError.of({ _tag: 'TemplateUnavailable' }, path),
                });
            }),
        });

    // --- [RENDERING]

    static readonly render = Effect.fn('Renderer.render', { captureStackTrace: false })(function* <S extends Schema.Codec<unknown, unknown>>(page: Page<S>, value: S['Type'], options: RenderOptions = {}) {
        const [{ shell, defaults }, context, request, requestScope] = yield* Effect.all([Renderer, Effect.context<never>(), Effect.serviceOption(HttpServerRequest.HttpServerRequest), Effect.serviceOption(Scope.Scope)]);
        const [parsed, json, { renderToReadableStream }] = yield* Effect.all([shell(options.template ?? '/'), page.isVoid ? Effect.undefined : Effect.orDie(Schema.encodeEffect(page.data.json)(value)), Effect.promise(() => import('react-dom/server'))], { concurrency: 'unbounded' });
        const { scriptNonce, styleNonce, headers: baseHeaders } = yield* resolveResponseHeaders(options, defaults.security, request);
        const linkHeaders: string[] = [];
        const abortTimeout = options.timeout === undefined ? defaults.abortTimeout : Duration.fromInputUnsafe(options.timeout);
        const renderScope = yield* Scope.make();
        const signal = yield* Effect.abortSignal.pipe(Scope.provide(renderScope));
        const closeScope = Scope.close(renderScope, Exit.void);
        let timedOut = false;
        let suppressAbortError = false;
        const renderFailure = (cause?: unknown) => HostingError.of({ _tag: timedOut ? 'RenderTimeout' : 'RenderFailed' }, page.name)(cause);
        const timeoutFiber = yield* Duration.isFinite(abortTimeout)
            ? Effect.sleep(abortTimeout).pipe(
                  Effect.andThen(
                      Effect.sync(() => {
                          timedOut = true;
                      }),
                  ),
                  Effect.andThen(closeScope),
                  Effect.forkIn(renderScope),
              )
            : Effect.undefined;
        const cancelTimeout = timeoutFiber === undefined ? Effect.void : Fiber.interrupt(timeoutFiber);
        const runForkWithContext = Effect.runForkWith(context);
        const spanId = yield* Effect.option(Effect.currentSpan).pipe(Effect.map(Function.flow(Option.map(Struct.get('spanId')), Option.getOrUndefined)));
        const nonce = scriptNonce !== undefined && styleNonce !== undefined ? { script: scriptNonce, style: styleNonce } : scriptNonce;
        const rendered = yield* Effect.tryPromise({
            try: () =>
                renderToReadableStream(
                    page.document(value, json, {
                        ...parsed.attributes,
                        lang: options.lang ?? parsed.attributes.lang,
                        dir: options.dir ?? parsed.attributes.dir,
                        head: parsed.head(scriptNonce, styleNonce),
                    }),
                    {
                        signal,
                        ...(parsed.bootstrapModules.length > 0 ? { bootstrapModules: [...parsed.bootstrapModules] } : {}),
                        ...(nonce === undefined ? {} : { nonce }),
                        ...(options.identifierPrefix === undefined ? {} : { identifierPrefix: options.identifierPrefix }),
                        ...(options.progressiveChunkSize === undefined ? {} : { progressiveChunkSize: options.progressiveChunkSize }),
                        onHeaders: (reactHeaders) => {
                            const link = reactHeaders.get('link');
                            if (link !== null) {
                                linkHeaders.push(link);
                            }
                        },
                        onError: (error, info) => {
                            if (suppressAbortError) {
                                return;
                            }
                            const digest = options.onError?.(error, info) ?? spanId;
                            runForkWithContext(
                                Cause.die(error).pipe(
                                    Effect.logError,
                                    Effect.annotateLogs({
                                        page: page.name,
                                        ...(info.componentStack !== undefined && String.isNonEmpty(info.componentStack) ? { componentStack: info.componentStack } : {}),
                                        ...(digest === undefined ? {} : { digest }),
                                    }),
                                ),
                            );
                            return digest;
                        },
                    },
                ),
            catch: renderFailure,
        }).pipe(
            Effect.onError((cause) => {
                if (Cause.hasInterruptsOnly(cause)) {
                    suppressAbortError = true;
                }
                return closeScope;
            }),
        );
        const responseInit = {
            status: options.status ?? HttpStatus.fromLiteral('OK'),
            headers: linkHeaders.reduce((acc, link) => Headers.append(acc, 'link', link), baseHeaders),
            ...(options.cookies === undefined ? {} : { cookies: options.cookies }),
        };
        const abortStream = Effect.sync(() => {
            suppressAbortError = true;
        }).pipe(Effect.andThen(closeScope), Effect.andThen(Effect.promise(() => rendered.cancel().catch(Function.constVoid))));
        if (Option.exists(request, ({ method }) => method === 'HEAD')) {
            yield* abortStream;
            rendered.allReady.catch(Function.constVoid);
            return HttpServerResponse.empty(responseInit);
        }
        const effectiveMode = options.mode ?? (Option.exists(request, (req) => defaults.awaitAllReady?.(req) === true) ? 'allReady' : defaults.mode);
        if (effectiveMode === 'allReady') {
            yield* Effect.tryPromise({ try: () => rendered.allReady, catch: renderFailure }).pipe(
                Effect.flatMap(() => (timedOut ? renderFailure() : Effect.void)),
                Effect.ensuring(cancelTimeout),
                Effect.onError(Function.constant(abortStream)),
            );
        } else if (timeoutFiber !== undefined) {
            rendered.allReady
                .finally(() => {
                    runForkWithContext(cancelTimeout);
                })
                .catch(Function.constVoid);
        }
        const streamState = { started: false };
        yield* Option.match(requestScope, {
            onNone: () => Effect.void,
            onSome: (scope) =>
                Scope.addFinalizer(
                    scope,
                    Effect.suspend(() => (streamState.started ? Effect.void : abortStream)),
                ),
        });
        const stream = Stream.suspend(() => {
            streamState.started = true;
            return Stream.fromReadableStream<Uint8Array, HostingError>({ evaluate: () => rendered, onError: renderFailure, releaseLockOnEnd: true });
        }).pipe(Stream.ensuring(abortStream));
        return HttpServerResponse.stream(stream, responseInit);
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HEADERS]

const resolveResponseHeaders = Effect.fnUntraced(function* (options: RenderOptions, defaultSecurity: RendererConfig['security'], request: Option.Option<HttpServerRequest.HttpServerRequest>) {
    const needsNonce = options.csp !== undefined || options.cspReportOnly !== undefined;
    const random = yield* needsNonce ? Effect.serviceOption(SecureRandom.SecureRandom) : Effect.succeedNone;
    const nextNonce = Option.match(random, {
        onNone: () => Effect.sync(() => SecureRandom.randomBytesUnsafe(16)),
        onSome: (sr) => sr.randomBytes(16),
    }).pipe(Effect.map((bytes) => bytes.toBase64()));
    const scriptNonce = yield* needsNonce ? nextNonce : Effect.undefined;
    const styleNonce = yield* needsNonce && options.styleNonce === true ? nextNonce : Effect.undefined;
    const nonceOptions = { ...(scriptNonce === undefined ? {} : { scriptNonce }), ...(styleNonce === undefined ? {} : { styleNonce }) };
    const headers = yield* Effect.fromResult(
        Result.gen(function* () {
            const cspHeader = options.csp === undefined ? undefined : yield* Security.csp.serialize(options.csp, nonceOptions);
            const cspReportOnlyHeader = options.cspReportOnly === undefined ? undefined : yield* Security.csp.serialize(options.cspReportOnly, nonceOptions);
            const baseSecurity = options.security !== undefined || defaultSecurity !== undefined ? yield* Security.buildHeaders({ ...defaultSecurity, ...options.security }, Option.exists(request, Security.isHttpsRequest)) : {};
            return Headers.fromInput({
                ...baseSecurity,
                ...(options.headers === undefined ? {} : Headers.fromInput(options.headers)),
                'content-type': 'text/html; charset=utf-8',
                ...(cspHeader === undefined ? {} : { 'content-security-policy': cspHeader }),
                ...(cspReportOnlyHeader === undefined ? {} : { 'content-security-policy-report-only': cspReportOnlyHeader }),
            });
        }),
    );
    return { scriptNonce, styleNonce, headers };
});

// --- [TEMPLATE]

const getAttr = (element: DefaultTreeAdapterTypes.Element, name: string): string | undefined => element.attrs.find((attr) => attr.name === name)?.value;
const findElement = (nodes: readonly DefaultTreeAdapterTypes.ChildNode[], tagName: string): DefaultTreeAdapterTypes.Element | undefined => nodes.find((node): node is DefaultTreeAdapterTypes.Element => defaultTreeAdapter.isElementNode(node) && node.tagName === tagName);
const serializeNodes = (childNodes: readonly DefaultTreeAdapterTypes.ChildNode[]): string => serialize({ ...defaultTreeAdapter.createDocumentFragment(), childNodes: [...childNodes] });
const headNonceTarget = (node: DefaultTreeAdapterTypes.ChildNode): 'script' | 'style' | undefined => {
    if (!defaultTreeAdapter.isElementNode(node)) {
        return undefined;
    }
    if (node.tagName === 'script') {
        const rawType = getAttr(node, 'type');
        return rawType === undefined || !NON_EXECUTABLE_SCRIPT_TYPES.has(String.toLowerCase(String.split(rawType, ';')[0].trim())) ? 'script' : undefined;
    }
    if (node.tagName === 'style') {
        return 'style';
    }
    const rel = node.tagName === 'link' ? getAttr(node, 'rel') : undefined;
    if (rel === undefined) {
        return undefined;
    }
    const rels = String.split(String.toLowerCase(rel), /\s+/u);
    const asAttr = getAttr(node, 'as')?.toLowerCase();
    if (rels.includes('modulepreload') || (rels.includes('preload') && asAttr === 'script')) {
        return 'script';
    }
    return rels.includes('stylesheet') || (rels.includes('preload') && asAttr === 'style') ? 'style' : undefined;
};
const withNonceAttr = (element: DefaultTreeAdapterTypes.Element, nonce: string): DefaultTreeAdapterTypes.Element => ({
    ...element,
    attrs: [...element.attrs.filter(({ name }) => name !== 'nonce'), { name: 'nonce', value: nonce }],
});
const parseShell = Effect.fnUntraced(function* (path: string, source: string) {
    const doc = yield* Effect.try({
        try: () => parse(source, { sourceCodeLocationInfo: true }),
        catch: HostingError.of({ _tag: 'TemplateMalformed' }, path),
    });
    const htmlElement = findElement(doc.childNodes, 'html');
    const headElement = htmlElement === undefined ? undefined : findElement(htmlElement.childNodes, 'head');
    const bodyElement = htmlElement === undefined ? undefined : findElement(htmlElement.childNodes, 'body');
    if (htmlElement?.sourceCodeLocation === undefined || headElement?.sourceCodeLocation === undefined) {
        return yield* HostingError.of({ _tag: 'TemplateMalformed' }, path)();
    }
    const [bootstrapModules, headNodes] = Array.partition(headElement.childNodes, (node) => {
        if (!defaultTreeAdapter.isElementNode(node) || node.tagName !== 'script') {
            return Result.fail(node);
        }
        const typeAttr = getAttr(node, 'type');
        const src = getAttr(node, 'src');
        if (typeAttr === undefined || String.toLowerCase(typeAttr.trim()) !== 'module' || src === undefined || !String.isNonEmpty(src)) {
            return Result.fail(node);
        }
        const integrity = getAttr(node, 'integrity');
        const crossOrigin = getAttr(node, 'crossorigin');
        return Result.succeed<BootstrapScriptDescriptor>({
            src,
            ...(integrity === undefined ? {} : { integrity }),
            ...(crossOrigin === undefined ? {} : { crossOrigin }),
        });
    });
    const { Page: PageModule } = yield* Effect.promise(() => import('#/react/page'));
    const headHtml = serializeNodes(headNodes);
    const headEntries = headNodes.map((node) => ({ node, target: headNonceTarget(node) }));
    return {
        attributes: PageModule.documentAttributes(htmlElement.attrs, bodyElement?.attrs),
        bootstrapModules,
        head: (scriptNonce?: string, styleNonce?: string) => {
            if (scriptNonce === undefined && styleNonce === undefined) {
                return headHtml;
            }
            const nonces = { script: scriptNonce, style: styleNonce };
            return serializeNodes(
                headEntries.map(({ node, target }) => {
                    const nonce = target === undefined ? undefined : nonces[target];
                    return nonce !== undefined && defaultTreeAdapter.isElementNode(node) ? withNonceAttr(node, nonce) : node;
                }),
            );
        },
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Renderer };
