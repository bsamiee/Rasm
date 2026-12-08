import { HttpSecurityError } from '@rasm/http/errors';
import { Content } from '@rasm/http/message/content';
import { Array, Cause, Data, Effect, Equivalence, Option, Order, Predicate, type Redacted, Result, String } from 'effect';
import { Digest, Mac } from 'effect/crypto';
import { Base64, Hex } from 'effect/encoding';
import { Headers, HttpClientRequest, HttpServerRequest } from 'effect/http';
import { MIMEType } from 'whatwg-mimetype';
import { Scheme } from '#/signing/scheme';

// --- [TYPES] ---------------------------------------------------------------------------

type LoadedKey = Effect.Success<ReturnType<TwilioSignature['loadKey']>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });

// --- [MODELS] --------------------------------------------------------------------------

class TwilioSignature extends Data.Class<{ readonly algorithm: Mac.Algorithm }> {
    // --- [CONSTRUCTORS]

    static readonly signatureHeader = 'x-twilio-signature';
    static readonly sha1 = new TwilioSignature({ algorithm: Mac.hmacSha1 });
    static readonly sha256 = new TwilioSignature({ algorithm: Mac.hmacSha256 });

    // --- [KEYS]

    loadKey(input: Redacted.Redacted<string> | Mac.Key) {
        return Effect.gen({ self: this }, function* () {
            const [key, digest] = yield* Effect.all([Scheme.raw(TwilioSignature.signatureHeader, { algorithm: this.algorithm }).loadKey(input), Digest.Digest]);
            return { ...key, digest: (body: Uint8Array) => digest.digest(Digest.sha256, body) };
        });
    }

    // --- [PROTOCOL]

    sign(keys: Array.NonEmptyReadonlyArray<LoadedKey>, request: HttpClientRequest.HttpClientRequest) {
        return Effect.gen({ self: this }, function* () {
            const [url, body] = yield* Effect.all([
                request.pipe(
                    HttpClientRequest.removeHash,
                    HttpClientRequest.toUrl,
                    Effect.fromOption(() => new Cause.IllegalArgumentError(`url: ${request.url} is no absolute URL to sign`)),
                ),
                Content.bytes(request.body),
            ]);
            const { data, digest } = yield* Effect.fromResult(prepareMessage({ method: request.method, url, headers: request.headers, body }));
            yield* verifyBodyDigest(keys[0], body, digest);
            return HttpClientRequest.setHeader(request, TwilioSignature.signatureHeader, Base64.encode(yield* keys[0].sign(data)));
        }).pipe(Effect.catchTag('HttpSecurityError', ({ message }) => new Cause.IllegalArgumentError(message)));
    }

    verify(keys: Array.NonEmptyReadonlyArray<LoadedKey>, request: HttpServerRequest.HttpServerRequest) {
        return Effect.gen({ self: this }, function* () {
            const signature = yield* Headers.get(request.headers, TwilioSignature.signatureHeader).pipe(
                Result.fromOption(() => HttpSecurityError.of({ _tag: 'Unsigned' }, TwilioSignature.signatureHeader)),
                Result.flatMap((header) => Result.mapError(Base64.decode(header), () => HttpSecurityError.of({ _tag: 'Mismatch' }, TwilioSignature.signatureHeader))),
                Effect.fromResult,
            );
            const [url, body] = yield* Effect.all([Effect.fromOption(HttpServerRequest.toURL(request.modify({ url: request.originalUrl })), () => HttpSecurityError.of({ _tag: 'Unsigned' }, 'url')), request.arrayBuffer]);
            const { data, digest } = yield* Effect.fromResult(prepareMessage({ method: request.method, url, headers: request.headers, body: new Uint8Array(body) }));
            yield* Effect.flatMap(
                Effect.findFirst(keys, (key) => key.verify(signature, data)),
                Effect.fromOption(() => HttpSecurityError.of({ _tag: 'Mismatch' }, TwilioSignature.signatureHeader)),
            );
            yield* verifyBodyDigest(keys[0], new Uint8Array(body), digest);
            return { parameters: {} };
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const prepareMessage = ({ method, url, headers, body }: { readonly method: string; readonly url: URL; readonly headers: Headers.Headers; readonly body: Uint8Array }): Result.Result<{ readonly data: Uint8Array; readonly digest: Option.Option<Uint8Array> }, HttpSecurityError> =>
    Headers.get(headers, 'content-type').pipe(
        Option.flatMapNullishOr((value) => MIMEType.parse(value)?.essence),
        Option.contains('application/x-www-form-urlencoded'),
    )
        ? Result.try({
              try: () => {
                  const text = decoder.decode(body);
                  const pairs = Array.dedupeAdjacentWith(Array.sort(new URLSearchParams(text.startsWith('?') ? `%3F${text.slice(1)}` : text), Order.Tuple([Order.String, Order.String])), Equivalence.Tuple([Equivalence.String, Equivalence.String]));
                  return { data: encoder.encode(`${url.href}${pairs.map(([key, value]) => `${key}${value}`).join('')}`), digest: Option.none<Uint8Array>() };
              },
              catch: () => HttpSecurityError.of({ _tag: 'Mismatch' }, 'body'),
          })
        : Array.match(url.searchParams.getAll('bodySHA256'), {
              onEmpty: () =>
                  Result.liftPredicate(
                      { data: encoder.encode(url.href), digest: Option.none<Uint8Array>() },
                      () => String.toUpperCase(method) === 'GET' && body.length === 0,
                      () => HttpSecurityError.of({ _tag: 'Unsigned' }, 'bodySHA256'),
                  ),
              onNonEmpty: (digests) =>
                  Result.liftPredicate(digests, Predicate.isTupleOf(1), () => HttpSecurityError.of({ _tag: 'Mismatch' }, 'bodySHA256')).pipe(
                      Result.flatMap(([hex]) => Result.liftPredicate(hex, String.isNonEmpty, () => HttpSecurityError.of({ _tag: 'Unsigned' }, 'bodySHA256'))),
                      Result.flatMap((hex) => Result.mapBoth(Hex.decode(hex), { onSuccess: (digest) => ({ data: encoder.encode(url.href), digest: Option.some(digest) }), onFailure: () => HttpSecurityError.of({ _tag: 'Mismatch' }, 'bodySHA256') })),
                  ),
          });

const verifyBodyDigest = (key: LoadedKey, body: Uint8Array, digest: Option.Option<Uint8Array>) =>
    digest.pipe(
        Option.map((expected) =>
            Effect.filterOrFail(
                key.digest(body),
                (actual) => Mac.timingSafeEqual(actual, expected),
                () => HttpSecurityError.of({ _tag: 'Mismatch' }, 'bodySHA256'),
            ),
        ),
        Effect.transposeOption,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { TwilioSignature };
