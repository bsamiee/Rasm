import { Array, Cause, Data, Effect, Equivalence, Match, Option, Order, Redacted, Result, String } from 'effect';
import { CryptoError, Digest, Mac } from 'effect/crypto';
import { Base64, Hex } from 'effect/encoding';
import { Headers } from 'effect/http';
import type { Endpoint } from '#/endpoint';
import { WebhookError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type LoadedKey = Effect.Success<ReturnType<TwilioSignature['loadKey']>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });
const pairOrder = Order.Tuple([Order.String, Order.String]);
const pairEquivalence = Equivalence.Tuple([Equivalence.String, Equivalence.String]);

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
            const key = yield* Match.value(input).pipe(
                Match.when(Mac.isKey, (provided) =>
                    provided.algorithm.name === this.algorithm.name ? Effect.succeed(provided) : new CryptoError.CryptoError({ module: 'Mac', method: 'key', reason: new CryptoError.InvalidKey({ description: `expected ${this.algorithm.name} key, received ${provided.algorithm.name}` }) }),
                ),
                Match.orElse((secret) => Mac.key(this.algorithm, encoder.encode(Redacted.value(secret)))),
            );
            const [mac, digest] = yield* Effect.all([Mac.Mac, Digest.Digest]);
            return {
                canSign: true as const,
                sign: (data: Uint8Array) => mac.sign(key, data),
                verify: (signature: Uint8Array, data: Uint8Array) => mac.verify(key, signature, data),
                digest: (body: Uint8Array) => digest.digest(Digest.sha256, body),
            };
        });
    }

    // --- [PROTOCOL]

    signMessage(keys: Array.NonEmptyReadonlyArray<LoadedKey>, input: Parameters<Endpoint['protocol']['signMessage']>[1]): Effect.Effect<Headers.Headers, CryptoError.CryptoError | Cause.IllegalArgumentError> {
        return Effect.gen({ self: this }, function* () {
            const { data, digest } = yield* Effect.fromResult(prepareMessage(input));
            yield* verifyBodyDigest(keys[0], input.body, digest);
            return Headers.fromInput({ [this.signatureHeader]: Base64.encode(yield* keys[0].sign(data)) });
        }).pipe(Effect.catchTag('WebhookError', ({ message }) => new Cause.IllegalArgumentError(message)));
    }

    verifyMessage(keys: Array.NonEmptyReadonlyArray<LoadedKey>, input: Parameters<Endpoint['protocol']['verifyMessage']>[1]): Effect.Effect<{ readonly id: Option.Option<string> }, CryptoError.CryptoError | WebhookError> {
        return Effect.gen({ self: this }, function* () {
            const rawHeader = yield* Effect.fromOption(Headers.get(input.headers, this.signatureHeader), WebhookError.of({ _tag: 'Unsigned' }, this.signatureHeader));
            const signature = yield* Base64.decode(rawHeader).pipe(Result.mapError(WebhookError.of({ _tag: 'Mismatch' }, this.signatureHeader)), Effect.fromResult);
            const { data, digest } = yield* Effect.fromResult(prepareMessage(input));
            const matched = yield* Effect.findFirst(keys, (key) => key.verify(signature, data));
            yield* Effect.fromOption(matched, WebhookError.of({ _tag: 'Mismatch' }, this.signatureHeader));
            yield* verifyBodyDigest(keys[0], input.body, digest);
            return { id: Option.none() };
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const prepareFormMessage = (url: string, body: Uint8Array): Result.Result<{ readonly data: Uint8Array; readonly digest: Option.Option<Uint8Array> }, WebhookError> =>
    Result.try({
        try: () => {
            const text = decoder.decode(body);
            const pairs = Array.dedupeAdjacentWith(Array.sort(new URLSearchParams(text.startsWith('?') ? `%3F${text.slice(1)}` : text), pairOrder), pairEquivalence);
            return { data: encoder.encode(`${url}${pairs.map(([key, value]) => `${key}${value}`).join('')}`), digest: Option.none() };
        },
        catch: WebhookError.of({ _tag: 'Mismatch' }, 'body'),
    });

const prepareRawMessage = (method: string, url: string, body: Uint8Array): Result.Result<{ readonly data: Uint8Array; readonly digest: Option.Option<Uint8Array> }, WebhookError> => {
    const values = URL.parse(url, 'https://webhook.local')?.searchParams.getAll('bodySHA256') ?? [];
    const data = encoder.encode(url);
    return Match.value(values.length).pipe(
        Match.when(0, () => (String.toUpperCase(method) === 'GET' && body.length === 0 ? Result.succeed({ data, digest: Option.none<Uint8Array>() }) : Result.fail(WebhookError.of({ _tag: 'Unsigned' }, 'bodySHA256')()))),
        Match.when(1, () => {
            const first = values[0] ?? '';
            return String.isNonEmpty(first) ? Result.mapBoth(Hex.decode(first), { onSuccess: (digest) => ({ data, digest: Option.some(digest) }), onFailure: WebhookError.of({ _tag: 'Mismatch' }, 'bodySHA256') }) : Result.fail(WebhookError.of({ _tag: 'Unsigned' }, 'bodySHA256')());
        }),
        Match.orElse(() => Result.fail(WebhookError.of({ _tag: 'Mismatch' }, 'bodySHA256')())),
    );
};

const prepareMessage = (input: { readonly method: string; readonly url: string; readonly headers: Headers.Headers; readonly body: Uint8Array }): Result.Result<{ readonly data: Uint8Array; readonly digest: Option.Option<Uint8Array> }, WebhookError> =>
    Option.exists(Headers.get(input.headers, 'content-type'), (value) => String.toLowerCase(String.trim(String.split(value, ';')[0])) === 'application/x-www-form-urlencoded') ? prepareFormMessage(input.url, input.body) : prepareRawMessage(input.method, input.url, input.body);

const verifyBodyDigest = (key: LoadedKey, body: Uint8Array, digest: Option.Option<Uint8Array>): Effect.Effect<void, WebhookError> =>
    Option.match(digest, {
        onNone: () => Effect.void,
        onSome: (expectedDigest) => Effect.flatMap(key.digest(body), (expected) => (Mac.timingSafeEqual(expected, expectedDigest) ? Effect.void : WebhookError.of({ _tag: 'Mismatch' }, 'bodySHA256')())),
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { TwilioSignature };
