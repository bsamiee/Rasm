import { Cache, Context, Duration, Effect, Exit, FileSystem, Function, Layer, Option, Path, Result, String } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { type Cookies, Headers, HttpServerRequest, HttpServerResponse, HttpStatus } from 'effect/http';
import type { Component, View } from 'effect/ui';
import { type BrowserHost, HtmlServer } from 'effect/ui/html';
import { HostingError } from '#/errors';
import { Security } from '#/http/security';

// --- [TYPES] ---------------------------------------------------------------------------

interface RendererConfig {
    readonly readTemplate: (path: string) => Effect.Effect<string, HostingError>;
    readonly cache?: boolean | undefined;
    readonly budget?: Duration.Input | undefined;
    readonly noncePlaceholder?: string | undefined;
    readonly security?: Parameters<typeof Security.buildHeaders>[0] | undefined;
}

// --- [SERVICES] ------------------------------------------------------------------------

class Renderer extends Context.Service<Renderer>()('@rasm/web-hosting/html/renderer', {
    make: Effect.fnUntraced(function* ({ readTemplate, cache = true, budget = Duration.millis(500), noncePlaceholder, security }: RendererConfig) {
        const load = (path: string) =>
            readTemplate(path).pipe(
                Effect.filterOrFail(
                    (source) => ['<!--app-html-->', '</head>', '</body>'].every((marker) => source.includes(marker)),
                    () => HostingError.of({ _tag: 'Invalid' }, path)(),
                ),
            );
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
                        return Effect.fromOption(path.resolveWithin(resolvedRoot, normalized), HostingError.of({ _tag: 'Unavailable' }, templatePath)).pipe(Effect.flatMap(fs.readFileString), Effect.catchTag('PlatformError', HostingError.of({ _tag: 'Unavailable' }, templatePath)));
                    },
                });
            }),
        );
    static readonly fromFetcher = (assets: { readonly fetch: (request: Request) => Promise<Response> }, options?: Omit<RendererConfig, 'readTemplate'>) =>
        Renderer.layer({
            ...options,
            readTemplate: (path) =>
                Effect.tryPromise({ try: (signal: AbortSignal) => assets.fetch(new Request(new URL(path, 'http://localhost'), { signal })), catch: HostingError.of({ _tag: 'Unavailable' }, path) }).pipe(
                    Effect.filterOrElse(
                        ({ ok }) => ok,
                        (response) => Effect.promise(() => response.body?.cancel().catch(Function.constVoid) ?? Promise.resolve()).pipe(Effect.andThen(HostingError.of({ _tag: 'Unavailable', status: response.status }, path)())),
                    ),
                    Effect.flatMap((response) => Effect.tryPromise({ try: () => response.text(), catch: HostingError.of({ _tag: 'Unavailable' }, path) })),
                ),
        });

    // --- [RENDERING]

    static readonly render = Effect.fn('Renderer.render', { captureStackTrace: false })(function* <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L = unknown, RP = never>(
        component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & BrowserHost.HtmlRoot<V>,
        props: Component.PropsInput<Props, never, RP>,
        options: Pick<RendererConfig, 'budget' | 'noncePlaceholder' | 'security'> & {
            readonly status?: number | undefined;
            readonly headers?: Headers.Input | undefined;
            readonly cookies?: Cookies.Cookies | undefined;
            readonly template?: string | undefined;
            readonly key?: string | undefined;
            readonly static?: boolean | undefined;
            readonly includeProps?: boolean | undefined;
            readonly csp?: Parameters<typeof Security.csp.serialize>[0] | undefined;
            readonly cspReportOnly?: Parameters<typeof Security.csp.serialize>[0] | undefined;
            readonly styleNonce?: boolean | undefined;
        } = {},
    ) {
        const [{ shell, defaults }, request, nonce] = yield* Effect.all([
            Renderer,
            Effect.serviceOption(HttpServerRequest.HttpServerRequest),
            SecureRandom.SecureRandom.pipe(
                Effect.flatMap((random) => random.randomBytes(16)),
                Effect.map((bytes) => bytes.toBase64()),
                Effect.when(Effect.succeed(options.csp !== undefined || options.cspReportOnly !== undefined)),
                Effect.map(Option.getOrUndefined),
            ),
        ]);
        const styleNonce = options.styleNonce === true ? nonce : undefined;
        const [template, headers] = yield* Effect.all(
            [
                shell(options.template ?? '/'),
                Effect.fromResult(
                    Result.gen(function* () {
                        return {
                            ...(options.security === undefined && defaults.security === undefined ? {} : yield* Security.buildHeaders({ ...defaults.security, ...options.security }, Option.exists(request, Security.isHttpsRequest))),
                            ...Headers.fromInput(options.headers),
                            ...(options.csp === undefined ? {} : { 'content-security-policy': yield* Security.csp.serialize(options.csp, { scriptNonce: nonce, styleNonce }) }),
                            ...(options.cspReportOnly === undefined ? {} : { 'content-security-policy-report-only': yield* Security.csp.serialize(options.cspReportOnly, { scriptNonce: nonce, styleNonce }) }),
                        };
                    }),
                ),
            ],
            { concurrency: 'unbounded' },
        );
        const rendered = yield* HtmlServer.renderToHtml(component, props, { budget: options.budget ?? defaults.budget, key: options.key, static: options.static, includeProps: options.includeProps, nonce: styleNonce });
        yield* Effect.logError('Server render reported component failures').pipe(Effect.annotateLogs({ component: component.definition.name, failures: rendered.failures.length }), Effect.when(Effect.succeed(rendered.failures.length > 0)));
        const placeholder = options.noncePlaceholder ?? defaults.noncePlaceholder;
        const html = yield* Effect.try({
            try: () => HtmlServer.document(nonce === undefined && placeholder !== undefined && placeholder !== '' ? template.replaceAll(new RegExp(`\\s+nonce=(["'])${RegExp.escape(placeholder)}\\1`, 'giu'), '') : template, rendered, { nonce, noncePlaceholder: placeholder }),
            catch: HostingError.of({ _tag: 'Failed' }, component.definition.name),
        });
        return HttpServerResponse.text(html, { status: options.status ?? HttpStatus.fromLiteral('OK'), headers, cookies: options.cookies, contentType: 'text/html; charset=utf-8' });
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Renderer };
