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
const SOURCE_TOKEN = /^[[\u0021-\u007E]--[;,]]+$/v;

// --- [SERVICES] ------------------------------------------------------------------------

class Template extends Context.Service<Template>()('@rasm/web-hosting/rendering/template', {
    make: Effect.fnUntraced(function* (assets: AssetFetcher) {
        const document = yield* Effect.cachedWithTTL(readTemplate(assets), (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero));
        return { document };
    }),
}) {
    static readonly layer = (assets: AssetFetcher) => Layer.effect(Template, Template.make(assets));
    static readonly render = Effect.fn('Template.render', { captureStackTrace: false })(function* <S extends Schema.Codec<unknown, unknown>>(page: Page<S>, value: S['Type'], sources: Record.ReadonlyRecord<string, readonly string[]> = {}) {
        const [document, context, json] = yield* Effect.all([Template.use(Struct.get('document')), Effect.context<never>(), Effect.orDie(Schema.encodeEffect(page.data.json)(value))]);
        const security = page.policy === undefined ? undefined : yield* buildPolicy(page.policy, sources);
        const onError = (error: unknown, { componentStack }: { readonly componentStack?: string }) => {
            Effect.logError(Cause.die(error)).pipe(componentStack === undefined ? Function.identity : Effect.annotateLogs({ componentStack }), Effect.runSyncWith(context)<void, never>);
        };
        const rendered = yield* Effect.tryPromise({
            try: (signal) => renderToReadableStream(page.document(value, json, document), { signal, ...(security !== undefined && { nonce: security.nonce }), onError }),
            catch: (cause) => new Cause.UnknownError(cause, 'Template render'),
        });
        rendered.allReady.catch(Function.constVoid);
        return HttpServerResponse.stream(Stream.fromReadableStream<Uint8Array, Cause.UnknownError>({ evaluate: Function.constant(rendered), onError: (cause) => new Cause.UnknownError(cause, 'Template render') }), {
            contentType: 'text/html; charset=utf-8',
            ...(security !== undefined && { headers: { 'Content-Security-Policy': security.header } }),
        });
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
    return yield* Effect.fromOption(parts, () => new Cause.UnknownError(new Cause.NoSuchElementError(), 'Template language and head'));
});
const normalizePolicy = (entries: Record.ReadonlyRecord<string, readonly string[]>) => Record.mapEntries(entries, (values, key) => [String.toLowerCase(key), values]);
const mergeSources = (existing: readonly string[], added: readonly string[]) => {
    const combined = Array.dedupe([...existing, ...added]);
    return combined.length > 1 ? combined.filter((token) => token !== "'none'") : combined;
};
const appendNonce = (allowed: readonly string[], nonce: string) => (allowed.length === 1 && allowed[0] === "'none'" ? allowed : mergeSources(allowed, [nonce]));
const buildPolicy = Effect.fnUntraced(function* (policy: Record.ReadonlyRecord<string, readonly string[]>, sources: Record.ReadonlyRecord<string, readonly string[]>) {
    const random = yield* SecureRandom.SecureRandom;
    const nonce = Base64.encode(yield* random.randomBytes(16));
    const nonceToken = `'nonce-${nonce}'`;
    const merged = Record.union(normalizePolicy(policy), normalizePolicy(sources), mergeSources);
    const withScript = Record.set(
        merged,
        'script-src',
        Option.match(Record.get(merged, 'script-src'), {
            onSome: (allowed) => appendNonce(allowed, nonceToken),
            onNone: () => mergeSources(Option.getOrElse(Record.get(merged, 'default-src'), Array.empty), [nonceToken]),
        }),
    );
    const finalized = Record.modify(withScript, 'script-src-elem', (allowed) => appendNonce(allowed, nonceToken)).pipe(Option.getOrElse(() => withScript));
    const directives = yield* Effect.forEach(Record.toEntries(finalized), ([directive, allowed]) =>
        DIRECTIVE_NAME.test(directive) && allowed.every((token) => SOURCE_TOKEN.test(token)) ? Effect.succeed(allowed.length === 0 ? directive : `${directive} ${Array.dedupe(allowed).join(' ')}`) : new Cause.UnknownError({ directive, allowed }, `Invalid Content-Security-Policy directive ${directive}`),
    );
    return { nonce, header: directives.join('; ') };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Template };
