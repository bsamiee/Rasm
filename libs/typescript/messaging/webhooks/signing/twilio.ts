import { Array, Cause, Data, Effect, Option, Order, Redacted, Result, String } from 'effect';
import { CryptoError, Digest, Mac } from 'effect/crypto';
import { Base64, Hex } from 'effect/encoding';
import { Headers, Url } from 'effect/http';
import type { Endpoint } from '#/endpoint';
import { WebhookError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface LoadedKey {
    readonly canSign: true;
    readonly sign: (data: Uint8Array) => Effect.Effect<Uint8Array, CryptoError.CryptoError>;
    readonly verify: (signature: Uint8Array, data: Uint8Array) => Effect.Effect<boolean, CryptoError.CryptoError>;
    readonly digest: (body: Uint8Array) => Effect.Effect<Uint8Array>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });
const pairOrder = Order.Tuple([Order.String, Order.String]);

// --- [MODELS] --------------------------------------------------------------------------

class TwilioSignature extends Data.Class<{
    readonly signatureHeader: 'x-twilio-signature';
    readonly algorithm: Mac.Algorithm;
}> {
    // --- [CONSTRUCTORS]

    static readonly sha1 = new TwilioSignature({ signatureHeader: 'x-twilio-signature', algorithm: Mac.hmacSha1 });
    static readonly sha256 = new TwilioSignature({ signatureHeader: 'x-twilio-signature', algorithm: Mac.hmacSha256 });

    // --- [KEYS]

    loadKey(input: Redacted.Redacted<string> | Mac.Key): Effect.Effect<LoadedKey, CryptoError.CryptoError, Mac.Mac | Digest.Digest> {
        return Effect.gen({ self: this }, function* () {
            if (Mac.isKey(input) && input.algorithm.name !== this.algorithm.name) {
                return yield* new CryptoError.CryptoError({ module: 'Mac', method: 'key', reason: new CryptoError.InvalidKey({ description: `expected ${this.algorithm.name} key, received ${input.algorithm.name}` }) });
            }
            const [mac, digest] = yield* Effect.all([Mac.Mac, Digest.Digest]);
            const key = Mac.isKey(input) ? input : yield* Mac.key(this.algorithm, encoder.encode(Redacted.value(input)));
            return {
                canSign: true,
                sign: (data) => mac.sign(key, data),
                verify: (signature, data) => mac.verify(key, signature, data),
                digest: (body) => digest.digest(Digest.sha256, body),
            };
        });
    }

    // --- [PROTOCOL]

    signMessage(keys: Array.NonEmptyReadonlyArray<LoadedKey>, input: Parameters<Endpoint['protocol']['signMessage']>[1]): Effect.Effect<Headers.Headers, CryptoError.CryptoError | Cause.IllegalArgumentError> {
        return Effect.gen({ self: this }, function* () {
            const { data } = yield* Effect.fromResult(prepareMessage(input)).pipe(
                Effect.tap(({ digest }) => verifyBodyDigest(keys[0], input.body, digest)),
                Effect.mapError((error) => new Cause.IllegalArgumentError(error.message)),
            );
            return Headers.fromInput({ [this.signatureHeader]: Base64.encode(yield* keys[0].sign(data)) });
        });
    }

    verifyMessage(keys: Array.NonEmptyReadonlyArray<LoadedKey>, input: Parameters<Endpoint['protocol']['verifyMessage']>[1]): Effect.Effect<{ readonly id: Option.Option<string> }, CryptoError.CryptoError | WebhookError> {
        return Effect.gen({ self: this }, function* () {
            const rawHeader = yield* Effect.fromOption(Headers.get(input.headers, this.signatureHeader), WebhookError.of({ _tag: 'Unsigned' }, this.signatureHeader));
            const signature = yield* Effect.fromResult(Result.mapError(Base64.decode(rawHeader), WebhookError.of({ _tag: 'Mismatch' }, this.signatureHeader)));
            const { data, digest } = yield* Effect.fromResult(prepareMessage(input));
            const matched = yield* Effect.findFirst(keys, (key) => key.verify(signature, data));
            yield* Effect.fromOption(matched, WebhookError.of({ _tag: 'Mismatch' }, this.signatureHeader));
            yield* verifyBodyDigest(keys[0], input.body, digest);
            return { id: Option.none() };
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const prepareMessage = (input: { readonly method: string; readonly url: string; readonly headers: Headers.Headers; readonly body: Uint8Array }): Result.Result<{ readonly data: Uint8Array; readonly digest: Option.Option<Uint8Array> }, WebhookError> => {
    if (Option.exists(Headers.get(input.headers, 'content-type'), (value) => String.toLowerCase(String.trim(String.split(value, ';')[0])) === 'application/x-www-form-urlencoded')) {
        return Result.try({
            try: () => {
                const text = decoder.decode(input.body);
                const pairs = Array.dedupeAdjacentWith(Array.sort(new URLSearchParams(text.startsWith('?') ? `%3F${text.slice(1)}` : text), pairOrder), (left, right) => pairOrder(left, right) === 0);
                return { data: encoder.encode(`${input.url}${pairs.map(([key, value]) => `${key}${value}`).join('')}`), digest: Option.none() };
            },
            catch: WebhookError.of({ _tag: 'Mismatch' }, 'body'),
        });
    }
    const values = Result.match(Url.fromString(input.url, 'https://webhook.local'), { onSuccess: (parsed) => parsed.searchParams.getAll('bodySHA256'), onFailure: Array.empty<string> });
    const data = encoder.encode(input.url);
    if (!Array.isReadonlyArrayNonEmpty(values)) {
        return String.toUpperCase(input.method) === 'GET' && input.body.length === 0 ? Result.succeed({ data, digest: Option.none() }) : Result.fail(WebhookError.of({ _tag: 'Unsigned' }, 'bodySHA256')());
    }
    if (values.length > 1) {
        return Result.fail(WebhookError.of({ _tag: 'Mismatch' }, 'bodySHA256')());
    }
    return String.isNonEmpty(values[0]) ? Result.mapBoth(Hex.decode(values[0]), { onSuccess: (digest) => ({ data, digest: Option.some(digest) }), onFailure: WebhookError.of({ _tag: 'Mismatch' }, 'bodySHA256') }) : Result.fail(WebhookError.of({ _tag: 'Unsigned' }, 'bodySHA256')());
};

const verifyBodyDigest = (key: LoadedKey, body: Uint8Array, digest: Option.Option<Uint8Array>): Effect.Effect<void, WebhookError> =>
    Option.isNone(digest) ? Effect.void : Effect.flatMap(key.digest(body), (expected) => (Mac.timingSafeEqual(expected, digest.value) ? Effect.void : WebhookError.of({ _tag: 'Mismatch' }, 'bodySHA256')()));

// --- [EXPORTS] -------------------------------------------------------------------------

export { TwilioSignature };
