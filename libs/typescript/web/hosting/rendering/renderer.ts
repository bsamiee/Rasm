import { Array, Cache, Cause, Context, Duration, Effect, Exit, Fiber, Layer, Option, Record, Result, Schema, Scope, Stream, String } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { type Cookies, Headers, HttpServerRequest, HttpServerResponse, HttpStatus } from 'effect/http';
import { type DefaultTreeAdapterTypes, defaultTreeAdapter, parse, serialize } from 'parse5';
import type { ErrorInfo } from 'react';
import { type BootstrapScriptDescriptor, renderToReadableStream } from 'react-dom/server';
import { HostingError } from '#/error';
import type { Page } from '#/rendering/page';
import { Security } from '#/security';

// --- [TYPES] ---------------------------------------------------------------------------

type TemplateReader = (path: string) => Effect.Effect<string, HostingError>;
interface RendererConfig {
    readonly readTemplate: TemplateReader;
    readonly cache?: boolean;
    readonly mode?: 'stream' | 'allReady';
    readonly awaitAllReady?: (request: HttpServerRequest.HttpServerRequest) => boolean;
    readonly abortTimeout?: Duration.Input;
    readonly security?: Parameters<typeof Security.buildHeaders>[0];
}
interface RenderOptions {
    readonly status?: number;
    readonly headers?: Headers.Input;
    readonly cookies?: Cookies.Cookies;
    readonly template?: string;
    readonly mode?: 'stream' | 'allReady';
    readonly timeout?: Duration.Input;
    readonly csp?: Parameters<typeof Security.csp.serialize>[0];
    readonly cspReportOnly?: Parameters<typeof Security.csp.serialize>[0];
    readonly styleNonce?: boolean;
    readonly security?: Parameters<typeof Security.buildHeaders>[0];
    readonly lang?: string;
    readonly dir?: 'ltr' | 'rtl' | 'auto';
    readonly identifierPrefix?: string;
    readonly progressiveChunkSize?: number;
    readonly onError?: (error: unknown, info: ErrorInfo) => string | void;
}
interface HtmlShell {
    readonly lang: string | undefined;
    readonly dir: 'ltr' | 'rtl' | 'auto' | undefined;
    readonly htmlProps: Record.ReadonlyRecord<string, string>;
    readonly bodyProps: Record.ReadonlyRecord<string, string>;
    readonly headElement: DefaultTreeAdapterTypes.Element;
    readonly headNodes: readonly DefaultTreeAdapterTypes.ChildNode[];
    readonly bootstrapModules: readonly BootstrapScriptDescriptor[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_TEMPLATE = '/';
const DEFAULT_ABORT_TIMEOUT = Duration.seconds(10);
const NON_EXECUTABLE_SCRIPT_TYPES: ReadonlySet<string> = new Set(['application/json', 'application/ld+json', 'importmap', 'speculationrules']);

// --- [MODELS] --------------------------------------------------------------------------

const Direction = Schema.Literals(['ltr', 'rtl', 'auto']);

const resolveNonceOption = (scriptNonce: string | undefined, styleNonce: string | undefined) => {
    if (scriptNonce === undefined) {
        return {};
    }
    return { nonce: styleNonce === undefined ? scriptNonce : { script: scriptNonce, style: styleNonce } };
};
const isHttpsRequest = (request: Option.Option<HttpServerRequest.HttpServerRequest>): boolean =>
    Option.exists(request, (req) => Option.exists(HttpServerRequest.toURL(req), ({ protocol }) => protocol === 'https:') || Headers.get(req.headers, 'x-forwarded-proto').pipe(Option.exists((proto) => String.toLowerCase(proto) === 'https')));
const buildInitialHeaders = (options: RenderOptions, defaultSecurity: Parameters<typeof Security.buildHeaders>[0] | undefined, isHttps: boolean, cspHeader: string | undefined, cspReportOnlyHeader: string | undefined) => {
    const baseSecurity = options.security !== undefined || defaultSecurity !== undefined ? Security.buildHeaders({ ...defaultSecurity, ...options.security }, isHttps) : {};
    return Headers.fromInput({
        ...baseSecurity,
        ...(options.headers === undefined ? {} : Headers.fromInput(options.headers)),
        'content-type': 'text/html; charset=utf-8',
        ...(cspHeader === undefined ? {} : { 'content-security-policy': cspHeader }),
        ...(cspReportOnlyHeader === undefined ? {} : { 'content-security-policy-report-only': cspReportOnlyHeader }),
    });
};

// --- [SERVICES] ------------------------------------------------------------------------

class Renderer extends Context.Service<Renderer>()('@rasm/web-hosting/rendering/renderer', {
    make: Effect.fnUntraced(function* ({ readTemplate, cache = true, mode = 'stream', awaitAllReady, abortTimeout = DEFAULT_ABORT_TIMEOUT, security }: RendererConfig) {
        const parsed = yield* Cache.make({
            capacity: 32,
            timeToLive: cache ? Duration.infinity : Duration.zero,
            lookup: (path: string) => readTemplate(path).pipe(Effect.flatMap((source) => parseShell(path, source))),
        });
        return {
            shell: (path: string) => (cache ? Cache.get(parsed, path) : readTemplate(path).pipe(Effect.flatMap((source) => parseShell(path, source)))),
            defaults: { mode, awaitAllReady, abortTimeout: Duration.fromInputUnsafe(abortTimeout), security },
        };
    }),
}) {
    static readonly layer = (config: RendererConfig) => Layer.effect(Renderer, Renderer.make(config));
    static readonly fromFetcher = (assets: { readonly fetch: (request: Request) => Promise<Response> }, options?: Omit<RendererConfig, 'readTemplate'>) =>
        Renderer.layer({
            ...options,
            readTemplate: (path) =>
                Effect.tryPromise({
                    try: (signal) => assets.fetch(new Request(new URL(path, 'http://localhost'), { signal })),
                    catch: HostingError.of({ _tag: 'TemplateUnavailable', status: 503 }, `Template ${path}`),
                }).pipe(
                    Effect.filterOrFail(
                        ({ ok }) => ok,
                        ({ status }) => HostingError.of({ _tag: 'TemplateUnavailable', status }, `Template ${path}`)(),
                    ),
                    Effect.flatMap((response) =>
                        Effect.tryPromise({
                            try: () => response.text(),
                            catch: HostingError.of({ _tag: 'TemplateUnavailable', status: 502 }, `Template ${path}`),
                        }),
                    ),
                ),
        });

    static readonly render = Effect.fn('Renderer.render', { captureStackTrace: false })(function* <S extends Schema.Codec<unknown, unknown>>(page: Page<S>, value: S['Type'], options: RenderOptions = {}) {
        const [{ shell, defaults }, context, request] = yield* Effect.all([Renderer, Effect.context<never>(), Effect.serviceOption(HttpServerRequest.HttpServerRequest)]);
        const templatePath = options.template ?? DEFAULT_TEMPLATE;
        const [parsed, json] = yield* Effect.all([shell(templatePath), page.schema === Schema.Void ? Effect.undefined : Effect.orDie(Schema.encodeEffect(page.data.json)(value))]);
        const needsNonce = options.csp !== undefined || options.cspReportOnly !== undefined;
        const scriptNonce = needsNonce ? (yield* (yield* SecureRandom.SecureRandom).randomBytes(16)).toBase64() : undefined;
        const styleNonce = needsNonce && options.styleNonce === true ? (yield* (yield* SecureRandom.SecureRandom).randomBytes(16)).toBase64() : undefined;
        const nonceOptions = { ...(scriptNonce === undefined ? {} : { scriptNonce }), ...(styleNonce === undefined ? {} : { styleNonce }) };
        const cspHeader = options.csp === undefined ? undefined : yield* Security.csp.serialize(options.csp, nonceOptions);
        const cspReportOnlyHeader = options.cspReportOnly === undefined ? undefined : yield* Security.csp.serialize(options.cspReportOnly, nonceOptions);
        const headHtml = serializeHead(parsed, scriptNonce, styleNonce);
        let responseHeaders = buildInitialHeaders(options, defaults.security, isHttpsRequest(request), cspHeader, cspReportOnlyHeader);
        const abortTimeout = options.timeout === undefined ? defaults.abortTimeout : Duration.fromInputUnsafe(options.timeout);
        const renderScope = yield* Scope.make();
        const signal = yield* Effect.abortSignal.pipe(Scope.provide(renderScope));
        const closeScope = Scope.close(renderScope, Exit.void);
        const timeoutFiber = Duration.isFinite(abortTimeout) ? yield* Effect.sleep(abortTimeout).pipe(Effect.andThen(closeScope), Effect.forkIn(renderScope)) : undefined;
        const cancelTimeout = timeoutFiber === undefined ? Effect.void : Fiber.interrupt(timeoutFiber);
        const runWithContext = Effect.runSyncWith(context);
        const spanId = Option.match(yield* Effect.currentSpan.pipe(Effect.option), { onNone: () => undefined, onSome: (span) => span.spanId });
        const lang = options.lang ?? parsed.lang;
        const dir = options.dir ?? parsed.dir;
        const rendered = yield* Effect.tryPromise({
            try: () =>
                renderToReadableStream(
                    page.document(value, json, {
                        ...(lang === undefined ? {} : { lang }),
                        ...(dir === undefined ? {} : { dir }),
                        htmlProps: parsed.htmlProps,
                        bodyProps: parsed.bodyProps,
                        head: headHtml,
                        ...(scriptNonce === undefined ? {} : { nonce: scriptNonce }),
                    }),
                    {
                        signal,
                        ...(parsed.bootstrapModules.length > 0 ? { bootstrapModules: [...parsed.bootstrapModules] } : {}),
                        ...resolveNonceOption(scriptNonce, styleNonce),
                        ...(options.identifierPrefix === undefined ? {} : { identifierPrefix: options.identifierPrefix }),
                        ...(options.progressiveChunkSize === undefined ? {} : { progressiveChunkSize: options.progressiveChunkSize }),
                        onHeaders: (reactHeaders) => {
                            const link = reactHeaders.get('link');
                            if (link !== null) {
                                responseHeaders = Headers.append(responseHeaders, 'link', link);
                            }
                        },
                        onError: (error, info) => {
                            const custom = options.onError?.(error, info);
                            const digest = custom ?? spanId;
                            runWithContext(Cause.die(error).pipe(Effect.logError, Effect.annotateLogs({ page: page.name, componentStack: info.componentStack ?? '', ...(digest === undefined ? {} : { digest }) })));
                            return digest;
                        },
                    },
                ),
            catch: HostingError.of({ _tag: 'RenderFailed' }, page.name),
        }).pipe(
            Effect.onInterrupt(() => closeScope),
            Effect.onError(() => closeScope),
        );
        const responseInit = { status: options.status ?? HttpStatus.fromLiteral('OK'), headers: responseHeaders, ...(options.cookies === undefined ? {} : { cookies: options.cookies }) };
        if (Option.exists(request, ({ method }) => method === 'HEAD')) {
            yield* closeScope;
            rendered.allReady.catch(() => undefined);
            return HttpServerResponse.empty(responseInit);
        }
        const effectiveMode = options.mode ?? (Option.exists(request, (req) => defaults.awaitAllReady?.(req) === true) ? 'allReady' : defaults.mode);
        if (effectiveMode === 'allReady') {
            yield* Effect.tryPromise({
                try: () => rendered.allReady,
                catch: () => (signal.aborted ? HostingError.of({ _tag: 'RenderTimeout' }, page.name)() : HostingError.of({ _tag: 'RenderFailed' }, page.name)()),
            }).pipe(Effect.ensuring(cancelTimeout));
        } else if (timeoutFiber !== undefined) {
            const runForkWithContext = Effect.runForkWith(context);
            rendered.allReady
                .finally(() => {
                    runForkWithContext(cancelTimeout);
                })
                .catch(() => undefined);
        }
        const stream = Stream.fromReadableStream<Uint8Array, HostingError>({
            evaluate: () => rendered,
            onError: HostingError.of({ _tag: 'RenderFailed' }, page.name),
        }).pipe(Stream.ensuring(closeScope));
        return HttpServerResponse.stream(stream, responseInit);
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const getAttr = (element: DefaultTreeAdapterTypes.Element, name: string): string | undefined => element.attrs.find((attr) => attr.name === name)?.value;
const attrsToReactProps = (element: DefaultTreeAdapterTypes.Element, omit: ReadonlySet<string>): Record.ReadonlyRecord<string, string> => Record.fromEntries(Array.filterMap(element.attrs, ({ name, value }) => (omit.has(name) ? Result.failVoid : Result.succeed([name === 'class' ? 'className' : name, value] as const))));
const findElement = (nodes: readonly DefaultTreeAdapterTypes.ChildNode[], tagName: string): DefaultTreeAdapterTypes.Element | undefined => {
    for (const node of nodes) {
        if (defaultTreeAdapter.isElementNode(node) && node.tagName === tagName) {
            return node;
        }
    }
    return undefined;
};
const parseShell = (path: string, source: string): Effect.Effect<HtmlShell, HostingError> =>
    Effect.try({
        try: () => parse(source),
        catch: HostingError.of({ _tag: 'TemplateMalformed' }, path),
    }).pipe(
        Effect.flatMap((doc) => {
            const htmlElement = findElement(doc.childNodes, 'html');
            const headElement = htmlElement === undefined ? undefined : findElement(htmlElement.childNodes, 'head');
            const bodyElement = htmlElement === undefined ? undefined : findElement(htmlElement.childNodes, 'body');
            if (htmlElement === undefined || headElement === undefined) {
                return HostingError.of({ _tag: 'TemplateMalformed' }, path)();
            }
            const langAttr = getAttr(htmlElement, 'lang');
            const dirAttr = getAttr(htmlElement, 'dir');
            const dir = Schema.is(Direction)(dirAttr) ? dirAttr : undefined;
            const bootstrapModules: BootstrapScriptDescriptor[] = [];
            const headNodes: DefaultTreeAdapterTypes.ChildNode[] = [];
            for (const node of headElement.childNodes) {
                const isModuleScript = defaultTreeAdapter.isElementNode(node) && node.tagName === 'script' && getAttr(node, 'type') === 'module';
                const src = isModuleScript ? getAttr(node, 'src') : undefined;
                if (isModuleScript && src !== undefined && String.isNonEmpty(src)) {
                    const integrity = getAttr(node, 'integrity');
                    const crossOrigin = getAttr(node, 'crossorigin');
                    bootstrapModules.push({
                        src,
                        ...(integrity === undefined ? {} : { integrity }),
                        ...(crossOrigin === undefined ? {} : { crossOrigin }),
                    });
                } else {
                    headNodes.push(node);
                }
            }
            return Effect.succeed({
                lang: langAttr !== undefined && String.isNonEmpty(langAttr) ? langAttr : undefined,
                dir,
                htmlProps: attrsToReactProps(htmlElement, new Set(['lang', 'dir'])),
                bodyProps: bodyElement === undefined ? {} : attrsToReactProps(bodyElement, new Set()),
                headElement,
                headNodes,
                bootstrapModules,
            });
        }),
    );
const withNonceAttr = (element: DefaultTreeAdapterTypes.Element, nonce: string): DefaultTreeAdapterTypes.Element => ({
    ...element,
    attrs: [...element.attrs.filter(({ name }) => name !== 'nonce'), { name: 'nonce', value: nonce }],
});
const serializeHead = ({ headElement, headNodes }: HtmlShell, scriptNonce: string | undefined, styleNonce: string | undefined): string => {
    const stamped =
        scriptNonce === undefined && styleNonce === undefined
            ? headNodes
            : headNodes.map((node) => {
                  if (!defaultTreeAdapter.isElementNode(node)) {
                      return node;
                  }
                  if (scriptNonce !== undefined && node.tagName === 'script' && getAttr(node, 'src') === undefined) {
                      const type = getAttr(node, 'type');
                      if (type === undefined || !NON_EXECUTABLE_SCRIPT_TYPES.has(String.toLowerCase(type))) {
                          return withNonceAttr(node, scriptNonce);
                      }
                  }
                  if (styleNonce !== undefined && node.tagName === 'style') {
                      return withNonceAttr(node, styleNonce);
                  }
                  return node;
              });
    return serialize({ ...headElement, childNodes: [...stamped] });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Renderer };
