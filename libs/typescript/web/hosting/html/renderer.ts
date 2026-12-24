import { CacheControl } from '@rasm/http/message/cache-control';
import { ResponsePolicy } from '@rasm/http/policy/response';
import { Array, Cache, Context, Duration, Effect, Exit, type FileSystem, Function, Match, Option, type Path, Predicate, Record, Schema, String } from 'effect';
import { type Cookies, Headers, HttpServerResponse, HttpStatus } from 'effect/http';
import type { Component, View } from 'effect/ui';
import { type BrowserHost, HtmlServer } from 'effect/ui/html';
import { HostingError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

class Renderer extends Context.Service<Renderer>()('@rasm/web-hosting/html/renderer', {
    make: Effect.fnUntraced(function* (
        source: ((path: string) => Effect.Effect<string, HostingError>) | { readonly fetch: (request: Request) => Promise<Response> } | { readonly root: string; readonly fileSystem: Pick<FileSystem.FileSystem, 'readFileString'>; readonly path: Pick<Path.Path, 'resolve' | 'resolveWithin'> },
        {
            cache = true,
            budget = Duration.millis(500),
            noncePlaceholder,
            responses = ResponsePolicy.make({}),
            cacheControl,
        }: { readonly cache?: boolean | undefined; readonly budget?: Duration.Input | undefined; readonly noncePlaceholder?: string | undefined; readonly responses?: ResponsePolicy | undefined; readonly cacheControl?: CacheControl | undefined } = {},
    ) {
        const readTemplate = Match.value(source).pipe(
            Match.when(Predicate.isFunction, (read) => read),
            Match.when(
                Predicate.hasProperty('fetch'),
                (assets) => (path: string) =>
                    Effect.tryPromise({ try: (signal: AbortSignal) => assets.fetch(new Request(new URL(path, 'http://localhost'), { signal })), catch: HostingError.from({ _tag: 'Unavailable' }, path) }).pipe(
                        Effect.filterOrElse(
                            ({ ok }) => ok,
                            ({ body, status }) => Effect.promise(() => body?.cancel().catch(Function.constVoid) ?? Promise.resolve()).pipe(Effect.andThen(HostingError.of({ _tag: 'Unavailable', status }, path))),
                        ),
                        Effect.flatMap((response) => Effect.tryPromise({ try: () => response.text(), catch: HostingError.from({ _tag: 'Unavailable' }, path) })),
                    ),
            ),
            Match.orElse(({ root, fileSystem, path }) => {
                const resolved = path.resolve(root);
                return (templatePath: string) => {
                    const stripped = String.replace(/^\/+/v, '')(templatePath);
                    const normalized = stripped === '' || stripped.endsWith('/') ? `${stripped}index.html` : stripped;
                    return Effect.fromOption(path.resolveWithin(resolved, normalized), HostingError.from({ _tag: 'Unavailable' }, templatePath)).pipe(Effect.flatMap(fileSystem.readFileString), Effect.catchTag('PlatformError', HostingError.from({ _tag: 'Unavailable' }, templatePath)));
                };
            }),
        );
        const defaultStrip = Option.fromUndefinedOr(noncePlaceholder).pipe(Option.filter(String.isNonEmpty), Option.map(nonceAttribute));
        return {
            shell: cache ? yield* Cache.makeWith(readTemplate, { capacity: 32, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) }).pipe(Effect.map((cached) => (path: string) => Cache.get(cached, path))) : readTemplate,
            defaults: { budget, noncePlaceholder, responses },
            stripNonce: (template: string, override?: string): string =>
                (override === undefined || override === noncePlaceholder ? defaultStrip : Option.liftPredicate(override, String.isNonEmpty).pipe(Option.map(nonceAttribute))).pipe(Option.match({ onNone: () => template, onSome: (pattern) => template.replaceAll(pattern, '') })),
            cacheControl: yield* Option.fromUndefinedOr(cacheControl).pipe(Option.map(encodePolicy), Effect.transposeOption, Effect.orDie),
        };
    }),
}) {
    static readonly render = Effect.fn('Renderer.render', { captureStackTrace: false })(function* <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L = unknown, RP = never>(
        component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & BrowserHost.HtmlRoot<V>,
        props: Component.PropsInput<Props, never, RP>,
        options: Pick<NonNullable<Parameters<typeof Renderer.make>[1]>, 'budget' | 'noncePlaceholder' | 'responses'> & {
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
        const { shell, defaults, stripNonce, cacheControl } = yield* Renderer;
        const { headers, nonces } = yield* (options.responses ?? defaults.responses).issue();
        const template = yield* shell(options.template ?? '/');
        const rendered = yield* HtmlServer.renderToHtml(component, props, { budget: options.budget ?? defaults.budget, key: options.key, static: options.static, includeProps: options.includeProps, nonce: Option.getOrUndefined(nonces.style) });
        yield* Effect.forEach(rendered.failures, (failure) => Effect.logError('Server render reported a component failure', failure.cause).pipe(Effect.annotateLogs({ component: component.definition.name, path: failure.path, in: failure.in })), { discard: true });
        const html = yield* Effect.try({
            try: () => HtmlServer.document(Option.isNone(nonces.script) ? stripNonce(template, options.noncePlaceholder) : template, rendered, { nonce: Option.getOrUndefined(nonces.script), noncePlaceholder: options.noncePlaceholder ?? defaults.noncePlaceholder }),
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodePolicy = Schema.encodeEffect(CacheControl);

const nonceAttribute = (placeholder: string) => {
    const escaped = RegExp.escape(placeholder);
    return new RegExp(`\\s+nonce\\s*=\\s*(?:(["'])${escaped}\\1|${escaped}(?=[\\s/>]))`, 'giu');
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Renderer };
