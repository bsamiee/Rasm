import { HttpError } from '@rasm/http/errors';
import { bodyBytes } from '@rasm/http/message/body-bytes';
import { Array, Cause, Data, Effect, Equivalence, Option, Order, Predicate, type Redacted, Result, String } from 'effect';
import { Digest, Mac } from 'effect/crypto';
import { Base64, Hex } from 'effect/encoding';
import { Headers, HttpBody, HttpClientRequest, HttpServerRequest, UrlParams } from 'effect/http';
import { MIMEType } from 'whatwg-mimetype';
import { Scheme } from '#/signing/scheme';

// --- [VALUES] --------------------------------------------------------------------------

const encoder = new TextEncoder();
const decoder = new TextDecoder(undefined, { fatal: true, ignoreBOM: true });
const formContentType = HttpBody.urlParams(UrlParams.empty).contentType;

// --- [TYPES] ---------------------------------------------------------------------------

class TwilioSignature extends Data.Class<{ readonly algorithm: Mac.Algorithm }> {
    static readonly signatureHeader = 'x-twilio-signature';
    static readonly sha1 = new TwilioSignature({ algorithm: Mac.hmacSha1 });
    static readonly sha256 = new TwilioSignature({ algorithm: Mac.hmacSha256 });

    loadSigner(keys: Array.NonEmptyReadonlyArray<Redacted.Redacted<string> | Mac.Key>) {
        return Effect.map(this.#load(keys), ([[key], digest]) => ({
            sign: Effect.fnUntraced(
                function* (request: HttpClientRequest.HttpClientRequest) {
                    const [url, body] = yield* Effect.all([
                        request.pipe(
                            HttpClientRequest.removeHash,
                            HttpClientRequest.toUrl,
                            Effect.fromOption(() => new Cause.IllegalArgumentError(`url: ${request.url} is no absolute URL to sign`)),
                        ),
                        bodyBytes(request.body),
                    ]);
                    const message = yield* Effect.fromResult(prepareMessage({ method: request.method, url, headers: request.headers, body }));
                    yield* verifyBodyDigest(digest, body, message.digest);
                    return HttpClientRequest.setHeader(request, TwilioSignature.signatureHeader, Base64.encode(yield* key.sign(message.data)));
                },
                Effect.catchTag('HttpError', ({ message }) => new Cause.IllegalArgumentError(message)),
            ),
        }));
    }

    loadVerifier(keys: Array.NonEmptyReadonlyArray<Redacted.Redacted<string> | Mac.Key>) {
        return Effect.map(this.#load(keys), ([loaded, digest]) => ({
            verify: Effect.fnUntraced(function* (request: HttpServerRequest.HttpServerRequest) {
                const signature = yield* Headers.get(request.headers, TwilioSignature.signatureHeader).pipe(
                    Result.fromOption(() => HttpError.of({ _tag: 'Unsigned' }, TwilioSignature.signatureHeader)),
                    Result.flatMap((header) => Result.mapError(Base64.decode(header), () => HttpError.of({ _tag: 'Mismatch' }, TwilioSignature.signatureHeader))),
                    Effect.fromResult,
                );
                const [url, body] = yield* Effect.all([Effect.fromOption(HttpServerRequest.toURL(request.modify({ url: request.originalUrl })), () => HttpError.of({ _tag: 'Unsigned' }, 'url')), Effect.map(request.arrayBuffer, (bytes) => new Uint8Array(bytes))]);
                const message = yield* Effect.fromResult(prepareMessage({ method: request.method, url, headers: request.headers, body }));
                yield* Effect.flatMap(
                    Effect.findFirst(loaded, (key) => key.verify(signature, message.data)),
                    Effect.fromOption(() => HttpError.of({ _tag: 'Mismatch' }, TwilioSignature.signatureHeader)),
                );
                yield* verifyBodyDigest(digest, body, message.digest);
                return { parameters: {} };
            }),
        }));
    }

    #load(keys: Array.NonEmptyReadonlyArray<Redacted.Redacted<string> | Mac.Key>) {
        const { loader } = Scheme.raw(TwilioSignature.signatureHeader, { algorithm: this.algorithm });
        return Effect.all([Effect.forEach(keys, (key) => loader.load(key)), Digest.Digest]);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const prepareMessage = ({ method, url, headers, body }: { readonly method: string; readonly url: URL; readonly headers: Headers.Headers; readonly body: Uint8Array }): Result.Result<{ readonly data: Uint8Array; readonly digest: Option.Option<Uint8Array> }, HttpError> =>
    Headers.get(headers, 'content-type').pipe(
        Option.flatMapNullishOr((value) => MIMEType.parse(value)?.essence),
        Option.contains(formContentType),
    )
        ? Result.try({
              try: () => {
                  const text = decoder.decode(body);
                  const pairs = Array.dedupeAdjacentWith(Array.sort(new URLSearchParams(text.startsWith('?') ? `%3F${text.slice(1)}` : text), Order.Tuple([Order.String, Order.String])), Equivalence.Tuple([Equivalence.String, Equivalence.String]));
                  return { data: encoder.encode(`${url.href}${pairs.map(([key, value]) => `${key}${value}`).join('')}`), digest: Option.none<Uint8Array>() };
              },
              catch: () => HttpError.of({ _tag: 'Mismatch' }, 'body'),
          })
        : Array.match(url.searchParams.getAll('bodySHA256'), {
              onEmpty: () => (String.toUpperCase(method) === 'GET' && body.length === 0 ? Result.succeed({ data: encoder.encode(url.href), digest: Option.none<Uint8Array>() }) : Result.fail(HttpError.of({ _tag: 'Unsigned' }, 'bodySHA256'))),
              onNonEmpty: (digests) =>
                  Result.liftPredicate(digests, Predicate.isTupleOf(1), () => HttpError.of({ _tag: 'Mismatch' }, 'bodySHA256')).pipe(
                      Result.flatMap(([hex]) => Result.liftPredicate(hex, String.isNonEmpty, () => HttpError.of({ _tag: 'Unsigned' }, 'bodySHA256'))),
                      Result.flatMap((hex) => Result.mapBoth(Hex.decode(hex), { onSuccess: (digest) => ({ data: encoder.encode(url.href), digest: Option.some(digest) }), onFailure: () => HttpError.of({ _tag: 'Mismatch' }, 'bodySHA256') })),
                  ),
          });

const verifyBodyDigest = (digest: Digest.Digest['Service'], body: Uint8Array, stated: Option.Option<Uint8Array>) =>
    stated.pipe(
        Option.map((expected) =>
            Effect.filterOrFail(
                digest.digest(Digest.sha256, body),
                (actual) => Mac.timingSafeEqual(actual, expected),
                () => HttpError.of({ _tag: 'Mismatch' }, 'bodySHA256'),
            ),
        ),
        Effect.transposeOption,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { TwilioSignature };
