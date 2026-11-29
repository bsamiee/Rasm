import { load } from 'cheerio/slim';
import { Array, Cause, Context, Duration, Effect, Exit, Function, Layer, Option, Record, Schema, Stream, UndefinedOr } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Base64 } from 'effect/encoding';
import { HttpServerResponse } from 'effect/http';
import { renderToReadableStream } from 'react-dom/server';
import { HostingError } from '#/app/error';
import type { Page } from '#/rendering/page';

// --- [SERVICES] ------------------------------------------------------------------------

class Template extends Context.Service<Template, Effect.Effect<{ readonly lang: string; readonly head: string }, HostingError>>()('@rasm/web-hosting/rendering/template') {
    static readonly layer = (assets: { readonly fetch: (request: Request) => Promise<Response> }) =>
        Layer.effect(
            Template,
            Effect.tryPromise({ try: (signal) => assets.fetch(new Request('http://localhost/', { signal })), catch: HostingError.of('Template', 'fetch') }).pipe(
                Effect.filterOrFail(
                    ({ ok }) => ok,
                    ({ status }) => HostingError.of('Template', `answer ${status}`)(),
                ),
                Effect.flatMap((response) => Effect.tryPromise({ try: () => response.text(), catch: HostingError.of('Template', 'read') })),
                Effect.map((html) => load(html)),
                Effect.flatMap((document) => Effect.mapError(Effect.fromOption(Option.all({ lang: Option.fromUndefinedOr(document('html').attr('lang')), head: Option.fromNullOr(document('head').html()) })), HostingError.of('Template', 'language and head'))),
                Effect.cachedWithTTL((exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)),
            ),
        );
    static readonly render = Effect.fn('Template.render')(function* <S extends Schema.Codec<unknown, unknown>>(page: Page<S>, value: S['Type'], sources: Record.ReadonlyRecord<string, readonly string[]> = {}) {
        const [document, context, json, random] = yield* Effect.all([Effect.flatten(Template), Effect.context<never>(), Effect.orDie(Schema.encodeEffect(page.data.json)(value)), SecureRandom.SecureRandom]);
        const nonce = Base64.encode(yield* random.randomBytes(16));
        const rendered = yield* Effect.promise((signal) =>
            renderToReadableStream(page.document(value, json, document), {
                signal,
                nonce,
                onError: (error) => Cause.die(error).pipe(Effect.logError, Effect.runSyncWith(context)<void, never>),
            }),
        );
        const streamed = HttpServerResponse.stream(Stream.fromReadableStream<Uint8Array, HostingError>({ evaluate: Function.constant(rendered), onError: HostingError.of('Template', 'render') }), { contentType: 'text/html; charset=utf-8' });
        return UndefinedOr.match(page.policy, {
            onUndefined: () => streamed,
            onDefined: (policy) => {
                const merged = [sources, { 'script-src': [`'nonce-${nonce}'`] }].reduce((stated, added) => Record.union(stated, added, (held: readonly string[], more: readonly string[]) => Array.appendAll(held, more)), policy);
                return HttpServerResponse.setHeader(streamed, 'Content-Security-Policy', Record.collect(merged, (directive, allowed) => `${directive} ${Array.dedupe(allowed).join(' ')}`).join('; '));
            },
        });
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Template };
