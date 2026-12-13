import { CacheControl } from '@rasm/http/message/cache-control';
import { ResponsePolicy } from '@rasm/http/policy/response';
import { Array, Cache, Context, Duration, Effect, Exit, FileSystem, Function, Layer, Option, Path, Record, Schema, String } from 'effect';
import { type Cookies, Headers, HttpServerResponse, HttpStatus } from 'effect/http';
import type { Component, View } from 'effect/ui';
import { type BrowserHost, HtmlServer } from 'effect/ui/html';
import { HostingError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

interface RendererConfig {
    readonly readTemplate: (path: string) => Effect.Effect<string, HostingError>;
    readonly cache?: boolean | undefined;
    readonly budget?: Duration.Input | undefined;
    readonly noncePlaceholder?: string | undefined;
    readonly responses?: ResponsePolicy | undefined;
    readonly cacheControl?: CacheControl | undefined;
}

// --- [SERVICES] ------------------------------------------------------------------------

class Renderer extends Context.Service<Renderer>()('@rasm/web-hosting/html/renderer', {
    make: Effect.fnUntraced(function* ({ readTemplate, cache = true, budget = Duration.millis(500), noncePlaceholder, responses = ResponsePolicy.make({}), cacheControl }: RendererConfig) {
        return {
            shell: cache ? yield* Cache.makeWith(readTemplate, { capacity: 32, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) }).pipe(Effect.map((cached) => (path: string) => Cache.get(cached, path))) : readTemplate,
            defaults: { budget, noncePlaceholder, responses },
            cacheControl: yield* Option.fromUndefinedOr(cacheControl).pipe(
                Option.map((policy) => Schema.encodeEffect(CacheControl)(policy)),
                Effect.transposeOption,
                Effect.orDie,
            ),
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
                        return Effect.fromOption(path.resolveWithin(resolvedRoot, normalized), HostingError.from({ _tag: 'Unavailable' }, templatePath)).pipe(Effect.flatMap(fs.readFileString), Effect.catchTag('PlatformError', HostingError.from({ _tag: 'Unavailable' }, templatePath)));
                    },
                });
            }),
        );
    static readonly fromFetcher = (assets: { readonly fetch: (request: Request) => Promise<Response> }, options?: Omit<RendererConfig, 'readTemplate'>) =>
        Renderer.layer({
            ...options,
            readTemplate: (path) =>
                Effect.tryPromise({ try: (signal: AbortSignal) => assets.fetch(new Request(new URL(path, 'http://localhost'), { signal })), catch: HostingError.from({ _tag: 'Unavailable' }, path) }).pipe(
                    Effect.filterOrElse(
                        ({ ok }) => ok,
                        (response) => Effect.promise(() => response.body?.cancel().catch(Function.constVoid) ?? Promise.resolve()).pipe(Effect.andThen(HostingError.of({ _tag: 'Unavailable', status: response.status }, path))),
                    ),
                    Effect.flatMap((response) => Effect.tryPromise({ try: () => response.text(), catch: HostingError.from({ _tag: 'Unavailable' }, path) })),
                ),
        });

    // --- [RENDERING]

    static readonly render = Effect.fn('Renderer.render', { captureStackTrace: false })(function* <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L = unknown, RP = never>(
        component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & BrowserHost.HtmlRoot<V>,
        props: Component.PropsInput<Props, never, RP>,
        options: Pick<RendererConfig, 'budget' | 'noncePlaceholder' | 'responses'> & {
            readonly status?: number | undefined;
            readonly headers?: Headers.Input | undefined;
            readonly cookies?: Cookies.Cookies | undefined;
            readonly template?: string | undefined;
            readonly key?: string | undefined;
            readonly static?: boolean | undefined;
            readonly includeProps?: boolean | undefined;
            readonly tags?: readonly string[] | undefined;
        } = {},
    ) {
        const { shell, defaults, cacheControl } = yield* Renderer;
        const { headers, nonces } = yield* (options.responses ?? defaults.responses).issue();
        const template = yield* shell(options.template ?? '/');
        const rendered = yield* HtmlServer.renderToHtml(component, props, { budget: options.budget ?? defaults.budget, key: options.key, static: options.static, includeProps: options.includeProps, nonce: Option.getOrUndefined(nonces.style) });
        yield* Effect.forEach(rendered.failures, (failure) => Effect.logError('Server render reported a component failure', failure.cause).pipe(Effect.annotateLogs({ component: component.definition.name, path: failure.path, in: failure.in })), { discard: true });
        const placeholder = options.noncePlaceholder ?? defaults.noncePlaceholder;
        const html = yield* Effect.try({
            try: () =>
                HtmlServer.document(Option.isNone(nonces.script) && placeholder !== undefined && placeholder !== '' ? template.replaceAll(new RegExp(`\\s+nonce=(["'])${RegExp.escape(placeholder)}\\1`, 'giu'), '') : template, rendered, { nonce: Option.getOrUndefined(nonces.script), noncePlaceholder: placeholder }),
            catch: HostingError.from({ _tag: 'Invalid' }, component.definition.name),
        });
        return HttpServerResponse.text(html, {
            status: options.status ?? HttpStatus.fromLiteral('OK'),
            headers: { ...headers, ...Record.getSomes({ 'Cache-Control': cacheControl, 'Cache-Tag': Option.map(Option.liftPredicate(options.tags ?? [], Array.isReadonlyArrayNonEmpty), Array.join(',')) }), ...Headers.fromInput(options.headers) },
            cookies: options.cookies,
            contentType: 'text/html; charset=utf-8',
        });
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Renderer };
