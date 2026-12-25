import { HttpError } from '@rasm/http/errors';
import { bodyBytes } from '@rasm/http/message/body-bytes';
import { Array, Cause, Data, Effect, Equivalence, Order, Predicate, type Redacted, Result, String } from 'effect';
import { Digest, Mac } from 'effect/crypto';
import { Base64, Hex } from 'effect/encoding';
import { Headers, HttpClientRequest, HttpServerRequest } from 'effect/http';
import { MIMEType } from 'whatwg-mimetype';
import { SchemeKey } from '#/signing/key';

// --- [VALUES] --------------------------------------------------------------------------

const signatureHeader = 'x-twilio-signature';
const encoder = new TextEncoder();
const decoder = new TextDecoder(undefined, { fatal: true, ignoreBOM: true });

// --- [TYPES] ---------------------------------------------------------------------------

type Message = { readonly method: string; readonly url: URL; readonly headers: Headers.Headers; readonly body: Uint8Array };

class TwilioScheme extends Data.Class<{ readonly algorithm?: Mac.Algorithm | undefined }> {
    loadSigner(secrets: Array.NonEmptyReadonlyArray<Redacted.Redacted<string> | Mac.Key>) {
        return Effect.map(this.#load(secrets), ([[key], digest, mac]) => ({
            sign: Effect.fnUntraced(
                function* (request: HttpClientRequest.HttpClientRequest) {
                    const url = yield* request.pipe(
                        HttpClientRequest.removeHash,
                        HttpClientRequest.toUrl,
                        Effect.fromOption(() => new Cause.IllegalArgumentError(`${request.url} is no absolute URL to sign`)),
                    );
                    const content = yield* signedContent(digest, { method: request.method, url, headers: request.headers, body: yield* bodyBytes(request.body) });
                    return HttpClientRequest.setHeader(request, signatureHeader, Base64.encode(yield* mac.sign(key, content)));
                },
                Effect.catchTag('HttpError', ({ message }) => new Cause.IllegalArgumentError(message)),
            ),
        }));
    }

    loadVerifier(secrets: Array.NonEmptyReadonlyArray<Redacted.Redacted<string> | Mac.Key>) {
        return Effect.map(this.#load(secrets), ([keys, digest, mac]) => ({
            verify: Effect.fnUntraced(function* (request: HttpServerRequest.HttpServerRequest) {
                const mismatch = () => HttpError.of({ _tag: 'Mismatch' }, signatureHeader);
                const header = yield* Effect.fromOption(Headers.get(request.headers, signatureHeader), () => HttpError.of({ _tag: 'Unsigned' }, signatureHeader));
                const signature = yield* Effect.mapError(Effect.fromResult(Base64.decode(header)), mismatch);
                const url = yield* Effect.fromOption(HttpServerRequest.toURL(request.modify({ url: request.originalUrl })), () => HttpError.of({ _tag: 'Unsigned' }, 'url'));
                const content = yield* signedContent(digest, { method: request.method, url, headers: request.headers, body: new Uint8Array(yield* request.arrayBuffer) });
                yield* Effect.flatMap(
                    Effect.findFirst(keys, (key) => mac.verify(key, signature, content)),
                    Effect.fromOption(mismatch),
                );
                return { parameters: {} };
            }),
        }));
    }

    #load(secrets: Array.NonEmptyReadonlyArray<Redacted.Redacted<string> | Mac.Key>) {
        const { algorithm = Mac.hmacSha1 } = this;
        return Effect.all([Effect.forEach(secrets, (secret) => SchemeKey.macKey(algorithm, secret)), Digest.Digest, Mac.Mac]);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const signedForm = (url: URL, body: Uint8Array) =>
    Effect.try({
        try: () => {
            const text = decoder.decode(body);
            const fields = Array.sort(new URLSearchParams(text.startsWith('?') ? `%3F${text.slice(1)}` : text), Order.Tuple([Order.String, Order.String]));
            return encoder.encode(
                `${url.href}${Array.dedupeAdjacentWith(fields, Equivalence.Tuple([Equivalence.String, Equivalence.String]))
                    .flat()
                    .join('')}`,
            );
        },
        catch: () => HttpError.of({ _tag: 'Mismatch' }, 'body'),
    });

const signedUrl = Effect.fnUntraced(function* (digest: Digest.Digest['Service'], { method, url, body }: Message) {
    const stated = url.searchParams.getAll('bodySHA256');
    const mismatch = () => HttpError.of({ _tag: 'Mismatch' }, 'bodySHA256');
    const verified = Effect.fromResult(
        Result.gen(function* () {
            yield* Result.liftPredicate(stated, Array.some(String.isNonEmpty), () => HttpError.of({ _tag: 'Unsigned' }, 'bodySHA256'));
            const [hex] = yield* Result.liftPredicate(stated, Predicate.isTupleOf(1), mismatch);
            return yield* Result.mapError(Hex.decode(hex), mismatch);
        }),
    ).pipe(Effect.flatMap((expected) => Effect.filterOrFail(digest.digest(Digest.sha256, body), (actual) => Mac.timingSafeEqual(actual, expected), mismatch)));
    yield* method === 'GET' && body.length === 0 && stated.length === 0 ? Effect.void : verified;
    return encoder.encode(url.href);
});

const signedContent = (digest: Digest.Digest['Service'], message: Message) => (MIMEType.parse(message.headers['content-type'] ?? '')?.essence === 'application/x-www-form-urlencoded' ? signedForm(message.url, message.body) : signedUrl(digest, message));

// --- [EXPORTS] -------------------------------------------------------------------------

export { TwilioScheme };
