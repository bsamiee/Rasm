import { CacheControl } from '@rasm/http/message/cache-control';
import { ResponsePolicy } from '@rasm/http/policy/response';
import { Array, Cache, Context, Duration, Effect, Exit, Layer, Option, Record, Stream } from 'effect';
import { type Cookies, Headers, HttpServerResponse, HttpStatus } from 'effect/http';
import type { Component, View } from 'effect/ui';
import { type BrowserHost, HtmlServer } from 'effect/ui/html';
import { HostingError } from '#/errors';
import { ReservedNames } from '#/reserved-names';

// --- [TYPES] ---------------------------------------------------------------------------

interface PageOptions {
    readonly budget?: Duration.Input;
    readonly deadline?: Duration.Input;
    readonly noncePlaceholder?: string;
    readonly responses?: ResponsePolicy;
}

class HtmlRenderer extends Context.Service<HtmlRenderer>()('@rasm/web-hosting/html/renderer/HtmlRenderer', {
    make: Effect.fnUntraced(function* (read: (template: string) => Effect.Effect<string, HostingError>, { cache = true, cacheControl, ...pageOptions }: PageOptions & { readonly cache?: boolean | undefined; readonly cacheControl?: CacheControl | undefined } = {}) {
        const templates = yield* Cache.makeWith(read, { capacity: Number.POSITIVE_INFINITY, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) });
        return {
            cacheControl,
            pageOptions,
            template: (path: string, noncePlaceholder = pageOptions.noncePlaceholder ?? ReservedNames.noncePlaceholder) =>
                Effect.map(cache ? Cache.get(templates, path) : read(path), (shell) => (rendered: HtmlServer.Rendered<unknown>, nonce: string) => HtmlServer.document(shell.replaceAll(noncePlaceholder, nonce), rendered, { nonce })),
        };
    }),
}) {
    static readonly layer = (...input: Parameters<typeof HtmlRenderer.make>) => Layer.effect(HtmlRenderer, HtmlRenderer.make(...input));

    static readonly render = Effect.fn('HtmlRenderer.render', { captureStackTrace: false })(function* <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L = unknown, RP = never>(
        component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & BrowserHost.HtmlRoot<V>,
        props: Component.PropsInput<Props, never, RP>,
        {
            template = '/',
            status = HttpStatus.fromLiteral('OK'),
            headers,
            cookies,
            cacheTags = [],
            ...overrides
        }: PageOptions &
            Pick<NonNullable<Parameters<typeof HtmlServer.renderToHtml>[2]>, 'key' | 'static' | 'includeProps'> & {
                readonly status?: number | undefined;
                readonly headers?: Headers.Input | undefined;
                readonly cookies?: Cookies.Cookies | undefined;
                readonly template?: string | undefined;
                readonly cacheTags?: readonly string[] | undefined;
            } = {},
    ) {
        const renderer = yield* HtmlRenderer;
        const { responses = ResponsePolicy.make({}), noncePlaceholder, deadline, ...options } = { ...renderer.pageOptions, includeProps: overrides.static !== true, ...overrides };
        const [policy, fillTemplate] = yield* Effect.all([responses.issue(), renderer.template(template, noncePlaceholder)]);
        const settings = { ...options, nonce: policy.nonces.style };
        const page = yield* deadline === undefined ? Effect.map(HtmlServer.renderToHtml(component, props, settings), (rendered) => ({ ...rendered, late: Stream.empty })) : HtmlServer.renderToStream(component, props, { ...settings, deadline });
        const html = yield* Effect.try({ try: () => fillTemplate(page, policy.nonces.script ?? ''), catch: HostingError.from({ _tag: 'Invalid' }, component.definition.name) });
        const cacheHeaders = Record.getSomes({ 'cache-control': Option.map(Option.fromUndefinedOr(renderer.cacheControl), ({ header }) => header), 'cache-tag': Option.map(Option.liftPredicate(cacheTags, Array.isReadonlyArrayNonEmpty), Array.join(',')) });
        const response = {
            status: page.model === undefined ? HttpStatus.fromLiteral('InternalServerError') : status,
            headers: { ...policy.headers, ...(Array.isReadonlyArrayEmpty(page.failures) ? { ...cacheHeaders, ...Headers.fromInput(headers) } : { ...Headers.remove(Headers.fromInput(headers), 'cache-tag'), 'cache-control': CacheControl.noStore.header }) },
            cookies,
            contentType: 'text/html; charset=utf-8',
        };
        return page.state['~pending'] === undefined ? HttpServerResponse.text(html, response) : HttpServerResponse.stream(HtmlServer.streamDocument(html, page.late).pipe(Stream.encodeText), response);
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HtmlRenderer };
