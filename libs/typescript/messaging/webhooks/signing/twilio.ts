import { Array, Cause, Data, Effect, Equivalence, Option, Order, Predicate, type Redacted, Result, String } from 'effect';
import { Digest, Mac } from 'effect/crypto';
import { Base64, Hex } from 'effect/encoding';
import { Headers } from 'effect/http';
import { MIMEType } from 'whatwg-mimetype';
import { Delivery } from '#/delivery';
import type { Endpoint } from '#/endpoint';
import { WebhookError } from '#/errors';
import { Scheme } from '#/signing/scheme';

// --- [TYPES] ---------------------------------------------------------------------------

type LoadedKey = Effect.Success<ReturnType<TwilioSignature['loadKey']>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });

// --- [MODELS] --------------------------------------------------------------------------

class TwilioSignature extends Data.Class<{
    readonly signatureHeader: 'x-twilio-signature';
    readonly algorithm: Mac.Algorithm;
}> {
    // --- [CONSTRUCTORS]

    static readonly sha1 = new TwilioSignature({ signatureHeader: 'x-twilio-signature', algorithm: Mac.hmacSha1 });
    static readonly sha256 = new TwilioSignature({ signatureHeader: 'x-twilio-signature', algorithm: Mac.hmacSha256 });

    // --- [KEYS]

    loadKey(input: Redacted.Redacted<string> | Mac.Key) {
        return Effect.gen({ self: this }, function* () {
            const [key, digest] = yield* Effect.all([Scheme.raw(this.signatureHeader, { algorithm: this.algorithm }).loadKey(input), Digest.Digest]);
            return { ...key, digest: (body: Uint8Array) => digest.digest(Digest.sha256, body) };
        });
    }

    // --- [PROTOCOL]

    signMessage(keys: Array.NonEmptyReadonlyArray<LoadedKey>, input: Parameters<Endpoint['protocol']['signMessage']>[1]) {
        return Effect.gen({ self: this }, function* () {
            const { data, digest } = yield* Effect.fromResult(prepareMessage(input));
            yield* verifyBodyDigest(keys[0], input.body, digest);
            return Headers.fromInput({ [this.signatureHeader]: Base64.encode(yield* keys[0].sign(data)) });
        }).pipe(Effect.catchTag('WebhookError', ({ message }) => new Cause.IllegalArgumentError(message)));
    }

    verifyMessage(keys: Array.NonEmptyReadonlyArray<LoadedKey>, input: Parameters<Endpoint['protocol']['verifyMessage']>[1]): ReturnType<Endpoint['protocol']['verifyMessage']> {
        return Effect.gen({ self: this }, function* () {
            const signature = yield* Headers.get(input.headers, this.signatureHeader).pipe(
                Result.fromOption(WebhookError.of({ _tag: 'Unsigned' }, this.signatureHeader)),
                Result.flatMap((header) => Result.mapError(Base64.decode(header), WebhookError.of({ _tag: 'Mismatch' }, this.signatureHeader))),
                Effect.fromResult,
            );
            const { data, digest } = yield* Effect.fromResult(prepareMessage(input));
            yield* Effect.flatMap(
                Effect.findFirst(keys, (key) => key.verify(signature, data)),
                Effect.fromOption(WebhookError.of({ _tag: 'Mismatch' }, this.signatureHeader)),
            );
            yield* verifyBodyDigest(keys[0], input.body, digest);
            return { id: Option.none() };
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const prepareMessage = ({ method, url, headers, body }: Pick<Parameters<Endpoint['protocol']['verifyMessage']>[1], 'method' | 'url' | 'headers' | 'body'>): Result.Result<{ readonly data: Uint8Array; readonly digest: Option.Option<Uint8Array> }, WebhookError> =>
    Headers.get(headers, 'content-type').pipe(
        Option.flatMapNullishOr((value) => MIMEType.parse(value)?.essence),
        Option.contains('application/x-www-form-urlencoded'),
    )
        ? Result.try({
              try: () => {
                  const text = decoder.decode(body);
                  const pairs = Array.dedupeAdjacentWith(Array.sort(new URLSearchParams(text.startsWith('?') ? `%3F${text.slice(1)}` : text), Order.Tuple([Order.String, Order.String])), Equivalence.Tuple([Equivalence.String, Equivalence.String]));
                  return { data: encoder.encode(`${url}${pairs.map(([key, value]) => `${key}${value}`).join('')}`), digest: Option.none<Uint8Array>() };
              },
              catch: WebhookError.of({ _tag: 'Mismatch' }, 'body'),
          })
        : Array.match(URL.parse(url, Delivery.defaultUrl)?.searchParams.getAll('bodySHA256') ?? [], {
              onEmpty: () =>
                  Result.liftPredicate(
                      { data: encoder.encode(url), digest: Option.none<Uint8Array>() },
                      () => String.toUpperCase(method) === 'GET' && body.length === 0,
                      () => WebhookError.of({ _tag: 'Unsigned' }, 'bodySHA256')(),
                  ),
              onNonEmpty: (digests) =>
                  Result.liftPredicate(digests, Predicate.isTupleOf(1), () => WebhookError.of({ _tag: 'Mismatch' }, 'bodySHA256')()).pipe(
                      Result.flatMap(([hex]) => Result.liftPredicate(hex, String.isNonEmpty, () => WebhookError.of({ _tag: 'Unsigned' }, 'bodySHA256')())),
                      Result.flatMap((hex) => Result.mapBoth(Hex.decode(hex), { onSuccess: (digest) => ({ data: encoder.encode(url), digest: Option.some(digest) }), onFailure: WebhookError.of({ _tag: 'Mismatch' }, 'bodySHA256') })),
                  ),
          });

const verifyBodyDigest = (key: LoadedKey, body: Uint8Array, digest: Option.Option<Uint8Array>) =>
    digest.pipe(
        Option.map((expected) =>
            Effect.filterOrFail(
                key.digest(body),
                (actual) => Mac.timingSafeEqual(actual, expected),
                () => WebhookError.of({ _tag: 'Mismatch' }, 'bodySHA256')(),
            ),
        ),
        Effect.transposeOption,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { TwilioSignature };
