import { Cache, Context, Duration, Effect, Exit, FileSystem, Function, Layer, Option, Path, Result, String } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { type Cookies, Headers, HttpServerRequest, HttpServerResponse, HttpStatus } from 'effect/http';
import type { Component, View } from 'effect/ui';
import { type BrowserHost, HtmlServer } from 'effect/ui/html';
import { HostingError } from '#/error';
import { Security } from '#/http/security';

// --- [TYPES] ---------------------------------------------------------------------------

interface RendererConfig {
    readonly readTemplate: (path: string) => Effect.Effect<string, HostingError>;
    readonly cache?: boolean | undefined;
    readonly budget?: Duration.Input | undefined;
    readonly noncePlaceholder?: string | undefined;
    readonly security?: Parameters<typeof Security.buildHeaders>[0] | undefined;
}

interface RenderOptions {
    readonly status?: number | undefined;
    readonly headers?: Headers.Input | undefined;
    readonly cookies?: Cookies.Cookies | undefined;
    readonly template?: string | undefined;
    readonly budget?: Duration.Input | undefined;
    readonly key?: string | undefined;
    readonly static?: boolean | undefined;
    readonly includeProps?: boolean | undefined;
    readonly csp?: Parameters<typeof Security.csp.serialize>[0] | undefined;
    readonly cspReportOnly?: Parameters<typeof Security.csp.serialize>[0] | undefined;
    readonly styleNonce?: boolean | undefined;
    readonly noncePlaceholder?: string | undefined;
    readonly security?: Parameters<typeof Security.buildHeaders>[0] | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const REQUIRED_MARKERS = ['<!--app-html-->', '</head>', '</body>'] as const;

// --- [SERVICES] ------------------------------------------------------------------------

class Renderer extends Context.Service<Renderer>()('@rasm/web-hosting/html/renderer', {
    make: Effect.fnUntraced(function* ({ readTemplate, cache = true, budget = Duration.millis(500), noncePlaceholder, security }: RendererConfig) {
        const load = (path: string) => readTemplate(path).pipe(Effect.flatMap((source) => validateTemplate(path, source)));
        const cached = cache
            ? yield* Cache.makeWith(load, {
                  capacity: 32,
                  timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero),
              })
            : undefined;
        return {
            shell: cached === undefined ? load : (path: string) => Cache.get(cached, path),
            defaults: { budget, noncePlaceholder, security },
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

    static readonly render = Effect.fn('Renderer.render', { captureStackTrace: false })(function* <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L = unknown, RP = never>(
        component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & BrowserHost.HtmlRoot<V>,
        props: Component.PropsInput<Props, never, RP>,
        options: RenderOptions = {},
    ) {
        const [{ shell, defaults }, request] = yield* Effect.all([Renderer, Effect.serviceOption(HttpServerRequest.HttpServerRequest)]);
        const templatePath = options.template ?? '/';
        const [{ nonce, styleNonce, headers }, template] = yield* Effect.all([resolveResponseHeaders(options, defaults.security, request), shell(templatePath)], { concurrency: 'unbounded' });
        const rendered = yield* HtmlServer.renderToHtml(component, props, {
            budget: options.budget ?? defaults.budget,
            key: options.key,
            static: options.static,
            includeProps: options.includeProps,
            nonce: styleNonce,
        });
        if (rendered.failures.length > 0) {
            yield* Effect.logError('Server render reported component failures').pipe(Effect.annotateLogs({ component: component.definition.name, failures: rendered.failures.length }));
        }
        const responseInit = {
            status: options.status ?? HttpStatus.fromLiteral('OK'),
            headers,
            ...(options.cookies === undefined ? {} : { cookies: options.cookies }),
        };
        if (Option.exists(request, ({ method }) => method === 'HEAD')) {
            return HttpServerResponse.empty(responseInit);
        }
        const placeholder = options.noncePlaceholder ?? defaults.noncePlaceholder;
        const preparedTemplate = prepareTemplate(template, nonce, placeholder);
        const html = yield* Effect.try({
            try: () => HtmlServer.document(preparedTemplate, rendered, { nonce }),
            catch: HostingError.of({ _tag: 'RenderFailed' }, component.definition.name),
        });
        return HttpServerResponse.text(html, responseInit);
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const validateTemplate = (path: string, source: string): Effect.Effect<string, HostingError> => (REQUIRED_MARKERS.every((marker) => source.includes(marker)) ? Effect.succeed(source) : HostingError.of({ _tag: 'TemplateMalformed' }, path)());

const prepareTemplate = (template: string, nonce: string | undefined, placeholder: string | undefined): string => {
    if (placeholder === undefined || !String.isNonEmpty(placeholder)) {
        return template;
    }
    if (nonce !== undefined) {
        return template.replaceAll(placeholder, () => nonce);
    }
    const escaped = RegExp.escape(placeholder);
    return template.replaceAll(new RegExp(`\\s+nonce=(?:"${escaped}"|'${escaped}')`, 'giu'), '');
};

const resolveResponseHeaders = Effect.fnUntraced(function* (options: RenderOptions, defaultSecurity: RendererConfig['security'], request: Option.Option<HttpServerRequest.HttpServerRequest>) {
    const needsNonce = options.csp !== undefined || options.cspReportOnly !== undefined;
    const random = yield* needsNonce ? Effect.serviceOption(SecureRandom.SecureRandom) : Effect.succeedNone;
    const nonce = yield* needsNonce
        ? Option.match(random, {
              onNone: () => Effect.sync(() => SecureRandom.randomBytesUnsafe(16)),
              onSome: (sr) => sr.randomBytes(16),
          }).pipe(Effect.map((bytes) => bytes.toBase64()))
        : Effect.undefined;
    const styleNonce = nonce !== undefined && options.styleNonce === true ? nonce : undefined;
    const nonceOptions = { ...(nonce === undefined ? {} : { scriptNonce: nonce }), ...(styleNonce === undefined ? {} : { styleNonce }) };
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
    return { nonce, styleNonce, headers };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Renderer, type RendererConfig, type RenderOptions };
