import { Array, Cache, Cause, Context, Duration, Effect, Exit, Fiber, Function, Layer, Option, Result, Schema, Scope, Stream, String } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { type Cookies, Headers, HttpServerRequest, HttpServerResponse, HttpStatus } from 'effect/http';
import { type DefaultTreeAdapterTypes, defaultTreeAdapter, parse, serialize } from 'parse5';
import type { ErrorInfo } from 'react';
import { type BootstrapScriptDescriptor, renderToReadableStream } from 'react-dom/server';
import { HostingError } from '#/error';
import { Security } from '#/http/security';
import { Page } from '#/rendering/page';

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
    readonly dir?: typeof Page.Direction.Type;
    readonly identifierPrefix?: string;
    readonly progressiveChunkSize?: number;
    readonly onError?: (error: unknown, info: ErrorInfo) => string | void;
}
interface HtmlShell {
    readonly lang: string | undefined;
    readonly dir: typeof Page.Direction.Type | undefined;
    readonly htmlProps: Parameters<Page['document']>[2]['htmlProps'];
    readonly bodyProps: Parameters<Page['document']>[2]['bodyProps'];
    readonly headHtml: string;
    readonly headNodes: readonly DefaultTreeAdapterTypes.ChildNode[];
    readonly bootstrapModules: readonly BootstrapScriptDescriptor[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_TEMPLATE = '/';
const DEFAULT_ABORT_TIMEOUT = Duration.seconds(10);
const NON_EXECUTABLE_SCRIPT_TYPES: ReadonlySet<string> = new Set(['application/json', 'application/ld+json', 'importmap', 'speculationrules']);
const HTML_OMIT_ATTRS: ReadonlySet<string> = new Set(['lang', 'dir']);

// --- [SERVICES] ------------------------------------------------------------------------

class Renderer extends Context.Service<Renderer>()('@rasm/web-hosting/rendering/renderer', {
    make: Effect.fnUntraced(function* ({ readTemplate, cache = true, mode = 'stream', awaitAllReady, abortTimeout = DEFAULT_ABORT_TIMEOUT, security }: RendererConfig) {
        const load = (path: string) => readTemplate(path).pipe(Effect.flatMap((source) => parseShell(path, source)));
        const shell = cache
            ? yield* Cache.makeWith(load, {
                  capacity: 32,
                  timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero),
              }).pipe(Effect.map((cached) => (path: string) => Cache.get(cached, path)))
            : load;
        return {
            shell,
            defaults: { mode, awaitAllReady, abortTimeout: Duration.fromInputUnsafe(abortTimeout), security },
        };
    }),
}) {
    // --- [LAYERS]

    static readonly layer = (config: RendererConfig) => Layer.effect(Renderer, Renderer.make(config));
    static readonly fromFetcher = (assets: { readonly fetch: (request: Request) => Promise<Response> }, options?: Omit<RendererConfig, 'readTemplate'>) =>
        Renderer.layer({
            ...options,
            readTemplate: (path) =>
                Effect.tryPromise({
                    try: (signal) => assets.fetch(new Request(new URL(path, 'http://localhost'), { signal })),
                    catch: HostingError.of({ _tag: 'TemplateUnavailable', status: HttpStatus.fromLiteral('ServiceUnavailable') }, path),
                }).pipe(
                    Effect.flatMap((response) =>
                        response.ok
                            ? Effect.tryPromise({
                                  try: () => response.text(),
                                  catch: HostingError.of({ _tag: 'TemplateUnavailable', status: HttpStatus.fromLiteral('BadGateway') }, path),
                              })
                            : Effect.promise(() => response.body?.cancel().catch(Function.constVoid) ?? Promise.resolve()).pipe(Effect.andThen(HostingError.of({ _tag: 'TemplateUnavailable', status: response.status }, path)())),
                    ),
                ),
        });

    // --- [RENDERING]

    static readonly render = Effect.fn('Renderer.render', { captureStackTrace: false })(function* <S extends Schema.Codec<unknown, unknown>>(page: Page<S>, value: S['Type'], options: RenderOptions = {}) {
        const [{ shell, defaults }, context, request] = yield* Effect.all([Renderer, Effect.context<never>(), Effect.serviceOption(HttpServerRequest.HttpServerRequest)]);
        const templatePath = options.template ?? DEFAULT_TEMPLATE;
        const [parsed, json] = yield* Effect.all([shell(templatePath), page.isVoid ? Effect.undefined : Effect.orDie(Schema.encodeEffect(page.data.json)(value))]);
        const needsNonce = options.csp !== undefined || options.cspReportOnly !== undefined;
        const random = yield* needsNonce ? Effect.serviceOption(SecureRandom.SecureRandom) : Effect.succeedNone;
        const nextNonce = () =>
            Option.match(random, {
                onNone: () => Effect.sync(() => SecureRandom.randomBytesUnsafe(16).toBase64()),
                onSome: (sr) => Effect.map(sr.randomBytes(16), (bytes) => bytes.toBase64()),
            });
        const scriptNonce = yield* needsNonce ? nextNonce() : Effect.undefined;
        const styleNonce = yield* needsNonce && options.styleNonce === true ? nextNonce() : Effect.undefined;
        const nonceOptions = { ...(scriptNonce === undefined ? {} : { scriptNonce }), ...(styleNonce === undefined ? {} : { styleNonce }) };
        const cspHeader = yield* options.csp === undefined ? Effect.undefined : Security.csp.serialize(options.csp, nonceOptions);
        const cspReportOnlyHeader = yield* options.cspReportOnly === undefined ? Effect.undefined : Security.csp.serialize(options.cspReportOnly, nonceOptions);
        const headHtml = serializeHead(parsed, scriptNonce, styleNonce);
        const baseHeaders = yield* buildInitialHeaders(options, defaults.security, Option.exists(request, Security.isHttpsRequest), cspHeader, cspReportOnlyHeader);
        const linkHeaders: string[] = [];
        const abortTimeout = options.timeout === undefined ? defaults.abortTimeout : Duration.fromInputUnsafe(options.timeout);
        const renderScope = yield* Scope.make();
        const signal = yield* Effect.abortSignal.pipe(Scope.provide(renderScope));
        const closeScope = Scope.close(renderScope, Exit.void);
        let timedOut = false;
        let suppressAbortError = false;
        const timeoutFiber = yield* Duration.isFinite(abortTimeout)
            ? Effect.sleep(abortTimeout).pipe(
                  Effect.andThen(
                      Effect.suspend(() => {
                          timedOut = true;
                          return closeScope;
                      }),
                  ),
                  Effect.forkIn(renderScope),
              )
            : Effect.undefined;
        const cancelTimeout = timeoutFiber === undefined ? Effect.void : Fiber.interrupt(timeoutFiber);
        const runForkWithContext = Effect.runForkWith(context);
        const currentSpan = yield* Effect.currentSpan.pipe(Effect.option);
        const spanId = Option.match(currentSpan, { onNone: () => undefined, onSome: (span) => span.spanId });
        const rendered = yield* Effect.tryPromise({
            try: () =>
                renderToReadableStream(
                    page.document(value, json, {
                        lang: options.lang ?? parsed.lang,
                        dir: options.dir ?? parsed.dir,
                        htmlProps: parsed.htmlProps,
                        bodyProps: parsed.bodyProps,
                        head: headHtml,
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
                                linkHeaders.push(link);
                            }
                        },
                        onError: (error, info) => {
                            if (suppressAbortError) {
                                return;
                            }
                            const custom = options.onError?.(error, info);
                            const digest = custom ?? spanId;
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
            catch: (cause) => (timedOut ? HostingError.of({ _tag: 'RenderTimeout' }, page.name)(cause) : HostingError.of({ _tag: 'RenderFailed' }, page.name)(cause)),
        }).pipe(
            Effect.onInterrupt(() => closeScope),
            Effect.onError(() => closeScope),
        );
        const responseHeaders = linkHeaders.reduce((acc, link) => Headers.append(acc, 'link', link), baseHeaders);
        const responseInit = { status: options.status ?? HttpStatus.fromLiteral('OK'), headers: responseHeaders, ...(options.cookies === undefined ? {} : { cookies: options.cookies }) };
        const abortStream = Effect.suspend(() => {
            suppressAbortError = true;
            return closeScope.pipe(Effect.andThen(Effect.promise(() => rendered.cancel().catch(Function.constVoid))));
        });
        if (Option.exists(request, ({ method }) => method === 'HEAD')) {
            yield* abortStream;
            rendered.allReady.catch(Function.constVoid);
            return HttpServerResponse.empty(responseInit);
        }
        const effectiveMode = options.mode ?? (Option.exists(request, (req) => defaults.awaitAllReady?.(req) === true) ? 'allReady' : defaults.mode);
        if (effectiveMode === 'allReady') {
            yield* Effect.tryPromise({
                try: () => rendered.allReady,
                catch: (cause) => (timedOut ? HostingError.of({ _tag: 'RenderTimeout' }, page.name)(cause) : HostingError.of({ _tag: 'RenderFailed' }, page.name)(cause)),
            }).pipe(
                Effect.flatMap(() => (timedOut ? HostingError.of({ _tag: 'RenderTimeout' }, page.name)() : Effect.void)),
                Effect.ensuring(cancelTimeout),
                Effect.onInterrupt(() => abortStream),
                Effect.onError(() => abortStream),
            );
        } else if (timeoutFiber !== undefined) {
            rendered.allReady
                .finally(() => {
                    runForkWithContext(cancelTimeout);
                })
                .catch(Function.constVoid);
        }
        const stream = Stream.fromReadableStream<Uint8Array, HostingError>({
            evaluate: () => rendered,
            onError: (cause) => (timedOut ? HostingError.of({ _tag: 'RenderTimeout' }, page.name)(cause) : HostingError.of({ _tag: 'RenderFailed' }, page.name)(cause)),
        }).pipe(Stream.ensuring(closeScope));
        return HttpServerResponse.stream(stream, responseInit);
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveNonceOption = (scriptNonce: string | undefined, styleNonce: string | undefined) => {
    if (scriptNonce === undefined) {
        return {};
    }
    return { nonce: styleNonce === undefined ? scriptNonce : { script: scriptNonce, style: styleNonce } };
};
const buildInitialHeaders = (options: RenderOptions, defaultSecurity: Parameters<typeof Security.buildHeaders>[0] | undefined, isHttps: boolean, cspHeader: string | undefined, cspReportOnlyHeader: string | undefined) =>
    Effect.try({
        try: () => {
            const baseSecurity = options.security !== undefined || defaultSecurity !== undefined ? Security.buildHeaders({ ...defaultSecurity, ...options.security }, isHttps) : {};
            return Headers.fromInput({
                ...baseSecurity,
                ...(options.headers === undefined ? {} : Headers.fromInput(options.headers)),
                'content-type': 'text/html; charset=utf-8',
                ...(cspHeader === undefined ? {} : { 'content-security-policy': cspHeader }),
                ...(cspReportOnlyHeader === undefined ? {} : { 'content-security-policy-report-only': cspReportOnlyHeader }),
            });
        },
        catch: (cause) => (Schema.is(HostingError)(cause) ? cause : HostingError.of({ _tag: 'InvalidPolicy', directive: 'security' }, 'headers')(cause)),
    });
const getAttr = (element: DefaultTreeAdapterTypes.Element, name: string): string | undefined => element.attrs.find((attr) => attr.name === name)?.value;
const findElement = (nodes: readonly DefaultTreeAdapterTypes.ChildNode[], tagName: string): DefaultTreeAdapterTypes.Element | undefined => nodes.find((node): node is DefaultTreeAdapterTypes.Element => defaultTreeAdapter.isElementNode(node) && node.tagName === tagName);
const serializeNodes = (childNodes: readonly DefaultTreeAdapterTypes.ChildNode[]): string => serialize({ ...defaultTreeAdapter.createDocumentFragment(), childNodes: [...childNodes] });
const parseShell = (path: string, source: string): Effect.Effect<HtmlShell, HostingError> =>
    Effect.try({
        try: () => parse(source, { sourceCodeLocationInfo: true }),
        catch: HostingError.of({ _tag: 'TemplateMalformed' }, path),
    }).pipe(
        Effect.flatMap((doc) => {
            const htmlElement = findElement(doc.childNodes, 'html');
            const headElement = htmlElement === undefined ? undefined : findElement(htmlElement.childNodes, 'head');
            const bodyElement = htmlElement === undefined ? undefined : findElement(htmlElement.childNodes, 'body');
            if (htmlElement?.sourceCodeLocation === undefined || headElement?.sourceCodeLocation === undefined) {
                return HostingError.of({ _tag: 'TemplateMalformed' }, path)();
            }
            const langAttr = getAttr(htmlElement, 'lang');
            const dirAttr = getAttr(htmlElement, 'dir');
            const normalizedDir = dirAttr === undefined ? undefined : String.toLowerCase(dirAttr);
            const dir = Schema.is(Page.Direction)(normalizedDir) ? normalizedDir : undefined;
            const [bootstrapModules, headNodes] = Array.partition(headElement.childNodes, (node) => {
                if (!defaultTreeAdapter.isElementNode(node) || node.tagName !== 'script') {
                    return Result.fail(node);
                }
                const typeAttr = getAttr(node, 'type');
                const isModuleScript = typeAttr !== undefined && String.toLowerCase(typeAttr.trim()) === 'module';
                const src = isModuleScript ? getAttr(node, 'src') : undefined;
                if (isModuleScript && src !== undefined && String.isNonEmpty(src)) {
                    const integrity = getAttr(node, 'integrity');
                    const crossOrigin = getAttr(node, 'crossorigin');
                    return Result.succeed<BootstrapScriptDescriptor>({
                        src,
                        ...(integrity === undefined ? {} : { integrity }),
                        ...(crossOrigin === undefined ? {} : { crossOrigin }),
                    });
                }
                return Result.fail(node);
            });
            return Effect.succeed({
                lang: langAttr !== undefined && String.isNonEmpty(langAttr) ? langAttr : undefined,
                dir,
                htmlProps: Page.toReactProps(htmlElement.attrs, HTML_OMIT_ATTRS),
                bodyProps: bodyElement === undefined ? {} : Page.toReactProps(bodyElement.attrs),
                headHtml: serializeNodes(headNodes),
                headNodes,
                bootstrapModules,
            });
        }),
    );
const withNonceAttr = (element: DefaultTreeAdapterTypes.Element, nonce: string): DefaultTreeAdapterTypes.Element => ({
    ...element,
    attrs: [...element.attrs.filter(({ name }) => name !== 'nonce'), { name: 'nonce', value: nonce }],
});
const isExecutableScript = (element: DefaultTreeAdapterTypes.Element): boolean => {
    const rawType = getAttr(element, 'type');
    if (rawType === undefined) {
        return true;
    }
    const [mime] = rawType.split(';');
    const normalized = String.toLowerCase((mime ?? '').trim());
    return !NON_EXECUTABLE_SCRIPT_TYPES.has(normalized);
};
const isStylesheetLink = (element: DefaultTreeAdapterTypes.Element): boolean => {
    const rel = getAttr(element, 'rel');
    return rel !== undefined && String.toLowerCase(rel).split(/\s+/u).includes('stylesheet');
};
const serializeHead = ({ headHtml, headNodes }: HtmlShell, scriptNonce: string | undefined, styleNonce: string | undefined): string => {
    if (scriptNonce === undefined && styleNonce === undefined) {
        return headHtml;
    }
    const stamped = headNodes.map((node) => {
        if (!defaultTreeAdapter.isElementNode(node)) {
            return node;
        }
        if (scriptNonce !== undefined && node.tagName === 'script' && isExecutableScript(node)) {
            return withNonceAttr(node, scriptNonce);
        }
        if (styleNonce !== undefined && (node.tagName === 'style' || (node.tagName === 'link' && isStylesheetLink(node)))) {
            return withNonceAttr(node, styleNonce);
        }
        return node;
    });
    return serializeNodes(stamped);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Renderer };
