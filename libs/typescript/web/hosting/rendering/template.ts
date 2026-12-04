import { load } from 'cheerio/slim';
import { Array, Cause, Context, Duration, Effect, Exit, Function, Layer, Option, Record, Schema, Stream, String, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Base64 } from 'effect/encoding';
import { HttpServerResponse } from 'effect/http';
import { renderToReadableStream } from 'react-dom/server';
import type { Page } from '#/rendering/page';

// --- [TYPES] ---------------------------------------------------------------------------

interface AssetFetcher {
    readonly fetch: (request: Request) => Promise<Response>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIRECTIVE_NAME = /^[a-z0-9-]+$/iu;
const PRINTABLE_ASCII = /^[\u0021-\u007E]+$/u;

// --- [SERVICES] ------------------------------------------------------------------------

class Template extends Context.Service<Template>()('@rasm/web-hosting/rendering/template', {
    make: Effect.fnUntraced(function* (assets: AssetFetcher) {
        const document = yield* Effect.cachedWithTTL(readTemplate(assets), (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero));
        return { document };
    }),
}) {
    static readonly layer = (assets: AssetFetcher) => Layer.effect(Template, Template.make(assets));
    static readonly render = Effect.fn('Template.render')(function* <S extends Schema.Codec<unknown, unknown>>(page: Page<S>, value: S['Type'], sources: Record.ReadonlyRecord<string, readonly string[]> = {}) {
        const [document, context, json, random] = yield* Effect.all([Template.use(Struct.get('document')), Effect.context<never>(), Effect.orDie(Schema.encodeEffect(page.data.json)(value)), SecureRandom.SecureRandom]);
        const nonce = page.policy === undefined ? undefined : Base64.encode(yield* random.randomBytes(16));
        const header = page.policy === undefined || nonce === undefined ? undefined : yield* buildPolicy(page.policy, sources, nonce);
        const onError = (error: unknown, info: { readonly componentStack?: string }) => {
            const logged = Effect.logError(Cause.die(error));
            const annotated = info.componentStack === undefined ? logged : Effect.annotateLogs(logged, { componentStack: info.componentStack });
            Effect.runSyncWith(context)<void, never>(annotated);
        };
        const rendered = yield* Effect.tryPromise({
            try: (signal) => renderToReadableStream(page.document(value, json, document), { signal, ...(nonce === undefined ? {} : { nonce }), onError }),
            catch: (cause) => new Cause.UnknownError(cause, 'Template render'),
        });
        rendered.allReady.catch(Function.constVoid);
        const streamed = HttpServerResponse.stream(Stream.fromReadableStream<Uint8Array, Cause.UnknownError>({ evaluate: Function.constant(rendered), onError: (cause) => new Cause.UnknownError(cause, 'Template render') }), { contentType: 'text/html; charset=utf-8' });
        return header === undefined ? streamed : HttpServerResponse.setHeader(streamed, 'Content-Security-Policy', header);
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const readTemplate = Effect.fnUntraced(function* (assets: AssetFetcher) {
    const response = yield* Effect.tryPromise({ try: (signal) => assets.fetch(new Request('http://localhost/', { signal })), catch: (cause) => new Cause.UnknownError(cause, 'Template fetch') });
    if (!response.ok) {
        yield* Effect.ignore(Effect.tryPromise({ try: () => response.body?.cancel() ?? Promise.resolve(), catch: Function.constVoid }));
        return yield* new Cause.UnknownError(response.status, `Template answer ${response.status}`);
    }
    const html = yield* Effect.tryPromise({ try: () => response.text(), catch: (cause) => new Cause.UnknownError(cause, 'Template read') });
    const parsed = load(html);
    const parts = Option.all({ lang: Option.fromUndefinedOr(parsed('html').attr('lang')).pipe(Option.filter(String.isNonEmpty)), head: Option.fromNullOr(parsed('head').html()) });
    return yield* Effect.fromOption(parts).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, 'Template language and head')));
});
const isSourceToken = (token: string) => PRINTABLE_ASCII.test(token) && !token.includes(';') && !token.includes(',');
const normalizePolicy = (entries: Record.ReadonlyRecord<string, readonly string[]>) => Record.mapEntries(entries, (values, key) => [String.toLowerCase(key), values]);
const mergeSources = (existing: readonly string[], added: readonly string[]) => {
    const combined = Array.dedupe([...existing, ...added]);
    return combined.length > 1 ? combined.filter((token) => token !== "'none'") : combined;
};
const appendNonce = (allowed: readonly string[], nonce: string) => (allowed.length === 1 && allowed[0] === "'none'" ? allowed : mergeSources(allowed, [nonce]));
const buildPolicy = Effect.fnUntraced(function* (policy: Record.ReadonlyRecord<string, readonly string[]>, sources: Record.ReadonlyRecord<string, readonly string[]>, nonce: string) {
    const merged = Record.union(normalizePolicy(policy), normalizePolicy(sources), mergeSources);
    const nonceToken = `'nonce-${nonce}'`;
    const withScript = Record.set(
        merged,
        'script-src',
        Option.match(Record.get(merged, 'script-src'), {
            onSome: (allowed) => appendNonce(allowed, nonceToken),
            onNone: () => mergeSources(Option.getOrElse(Record.get(merged, 'default-src'), Array.empty), [nonceToken]),
        }),
    );
    const finalized = Option.match(Record.get(withScript, 'script-src-elem'), {
        onSome: (allowed) => Record.set(withScript, 'script-src-elem', appendNonce(allowed, nonceToken)),
        onNone: () => withScript,
    });
    for (const [directive, allowed] of Record.toEntries(finalized)) {
        if (!DIRECTIVE_NAME.test(directive) || !allowed.every(isSourceToken)) {
            return yield* new Cause.UnknownError({ directive, allowed }, `Invalid Content-Security-Policy directive ${directive}`);
        }
    }
    return Record.collect(finalized, (directive, allowed) => (allowed.length === 0 ? directive : `${directive} ${Array.dedupe(allowed).join(' ')}`)).join('; ');
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Template };
