import { Array, Bytes, Cause, Data, DateTime, Duration, Effect, Function, Option, Redacted, Result, Schema, SchemaGetter, String } from 'effect';
import { type CryptoError, Digest, Mac, SecureRandom, Signature } from 'effect/crypto';
import { Base64, type EncodingError, Hex } from 'effect/encoding';
import { Headers } from 'effect/http';
import type { Endpoint } from '#/endpoint';
import { WebhookError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type SignInput = Parameters<Endpoint['protocol']['signMessage']>[1];
type VerifyInput = Parameters<Endpoint['protocol']['verifyMessage']>[1];
interface LoadedKey<ESign> {
    readonly label: string;
    readonly canSign: boolean;
    readonly sign: (content: Uint8Array) => Effect.Effect<Uint8Array, ESign>;
    readonly verify: (signature: Uint8Array, content: Uint8Array) => Effect.Effect<boolean, CryptoError.CryptoError>;
    readonly challengeKey: Option.Option<Uint8Array>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const challengeDomain = encoder.encode('wev-v1');
const secretPrefix = 'whsec_';
const privatePrefix = 'whsk_';
const publicPrefix = 'whpk_';
const withSha256 = Effect.asSome(Digest.Digest);

// --- [MODELS] --------------------------------------------------------------------------

const epochSeconds = Schema.String.check(Schema.isPattern(/^\d+$/u)).pipe(
    Schema.decodeTo(Schema.FiniteFromString),
    Schema.decodeTo(Schema.DateTimeUtcFromMillis, {
        decode: SchemaGetter.transform((seconds) => seconds * 1000),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);

class SymmetricKey extends Data.Class<{ readonly algorithm: Mac.Algorithm; readonly label: string }> {
    load(input: Redacted.Redacted<string> | Mac.Key) {
        return Mac.isKey(input) ? loadMacKey(this.label, input) : Effect.flatMap(Mac.key(this.algorithm, encoder.encode(Redacted.value(input))), (key) => loadMacKey(this.label, key));
    }
}

class PrehashedEd25519Key extends Data.Class<{ readonly endpointId: string }> {
    load(input: Redacted.Redacted<string> | Signature.PrivateKey<Signature.Ed25519> | Signature.PublicKey<Signature.Ed25519>) {
        if (!Redacted.isRedacted(input)) {
            return loadEd25519Key('v2a', input, withSha256, this.endpointId);
        }
        const text = Redacted.value(input);
        if (text.startsWith(privatePrefix)) {
            return decodeBase64Key(
                text.slice(privatePrefix.length),
                (bytes) => Signature.privateKey(Signature.ed25519, bytes),
                (key) => loadEd25519Key('v2a', key, withSha256, this.endpointId),
            );
        }
        const raw = text.startsWith(publicPrefix) ? text.slice(publicPrefix.length) : text;
        return decodeBase64Key(
            raw,
            (bytes) => Signature.publicKey(Signature.ed25519, bytes),
            (key) => loadEd25519Key('v2a', key, withSha256, this.endpointId),
        );
    }
}

const standardKey = {
    load: (input: Redacted.Redacted<string> | Mac.Key | Signature.PrivateKey<Signature.Ed25519> | Signature.PublicKey<Signature.Ed25519>): Effect.Effect<LoadedKey<CryptoError.CryptoError | Cause.IllegalArgumentError>, EncodingError.EncodingError | CryptoError.CryptoError, Mac.Mac | Signature.Signature> => {
        if (Mac.isKey(input)) {
            return loadMacKey('v1', input);
        }
        if (!Redacted.isRedacted(input)) {
            return loadEd25519Key('v1a', input, Effect.succeedNone);
        }
        const text = Redacted.value(input);
        if (text.startsWith(privatePrefix)) {
            return decodeBase64Key(
                text.slice(privatePrefix.length),
                (bytes) => Signature.privateKey(Signature.ed25519, bytes),
                (key) => loadEd25519Key('v1a', key, Effect.succeedNone),
            );
        }
        if (text.startsWith(publicPrefix)) {
            return decodeBase64Key(
                text.slice(publicPrefix.length),
                (bytes) => Signature.publicKey(Signature.ed25519, bytes),
                (key) => loadEd25519Key('v1a', key, Effect.succeedNone),
            );
        }
        const raw = text.startsWith(secretPrefix) ? text.slice(secretPrefix.length) : text;
        return decodeBase64Key(
            raw,
            (bytes) => Mac.key(Mac.hmacSha256, bytes),
            (key) => loadMacKey('v1', key),
        );
    },
};

const discordKey = {
    load: (input: Redacted.Redacted<string> | Signature.PrivateKey<Signature.Ed25519> | Signature.PublicKey<Signature.Ed25519>) => {
        if (!Redacted.isRedacted(input)) {
            return loadEd25519Key('', input, Effect.succeedNone);
        }
        return input.pipe(
            Redacted.value,
            Hex.decode,
            Effect.fromResult,
            Effect.flatMap((bytes) => Signature.publicKey(Signature.ed25519, bytes)),
            Effect.flatMap((key) => loadEd25519Key('', key, Effect.succeedNone)),
        );
    },
};

class Scheme<out ESecret = EncodingError.EncodingError, out ESign = CryptoError.CryptoError | Cause.IllegalArgumentError, out R = Mac.Mac | Signature.Signature, in K = Redacted.Redacted<string> | Mac.Key | Signature.PrivateKey<Signature.Ed25519> | Signature.PublicKey<Signature.Ed25519>> extends Data.Class<{
    readonly signatureHeader: string;
    readonly id: { readonly header: string; readonly signed: boolean } | undefined;
    readonly timestamp: Data.TaggedEnum<{ Header: { readonly name: string }; Entry: { readonly name: string } }> | undefined;
    readonly delimiters: { readonly separator: string; readonly valueSeparator: string } | undefined;
    readonly content: { readonly separator: string; readonly prefix?: string } | undefined;
    readonly encoding: Pick<typeof Hex, 'decode' | 'encode'>;
    readonly challenge: string | undefined;
    readonly loader: {
        readonly load: (input: K) => Effect.Effect<
            {
                readonly label: string;
                readonly canSign: boolean;
                readonly sign: (content: Uint8Array) => Effect.Effect<Uint8Array, ESign>;
                readonly verify: (signature: Uint8Array, content: Uint8Array) => Effect.Effect<boolean, CryptoError.CryptoError>;
                readonly challengeKey: Option.Option<Uint8Array>;
            },
            ESecret | CryptoError.CryptoError,
            R
        >;
    };
}> {
    // --- [CONSTRUCTORS]

    static readonly Timestamp = Data.taggedEnum<NonNullable<Scheme['timestamp']>>();

    static readonly prefixed = (prefix: string) =>
        Scheme.#make({
            signatureHeader: `${prefix}-signature`,
            id: { header: `${prefix}-id`, signed: true },
            timestamp: Scheme.Timestamp.Header({ name: `${prefix}-timestamp` }),
            delimiters: { separator: ' ', valueSeparator: ',' },
            content: { separator: '.' },
            encoding: Base64,
            challenge: 'v1',
            loader: standardKey,
        });

    static readonly standardAsymmetric = (endpointId: string) => {
        if (!String.isNonEmpty(endpointId) || endpointId.includes('.')) {
            throw new Cause.IllegalArgumentError('endpointId must be non-empty and must not contain "."');
        }
        return Scheme.#make({
            signatureHeader: 'webhook-signature',
            id: { header: 'webhook-id', signed: true },
            timestamp: Scheme.Timestamp.Header({ name: 'webhook-timestamp' }),
            delimiters: { separator: ' ', valueSeparator: ',' },
            content: { separator: '.', prefix: endpointId },
            encoding: Base64,
            challenge: 'v2a',
            loader: new PrehashedEd25519Key({ endpointId }),
        });
    };

    static readonly keyed = (
        signatureHeader: string,
        label: string,
        options: {
            readonly timestamp?: string | undefined;
            readonly idHeader?: string | undefined;
            readonly algorithm?: Mac.Algorithm | undefined;
        } = {},
    ) =>
        Scheme.#symmetric({
            signatureHeader,
            id: options.idHeader === undefined ? undefined : { header: options.idHeader, signed: false },
            timestamp: options.timestamp === undefined ? undefined : Scheme.Timestamp.Entry({ name: options.timestamp }),
            delimiters: { separator: ',', valueSeparator: '=' },
            content: options.timestamp === undefined ? undefined : { separator: '.' },
            encoding: Hex,
            challenge: undefined,
            loader: new SymmetricKey({ algorithm: options.algorithm ?? Mac.hmacSha256, label }),
        });

    static readonly standard = Scheme.prefixed('webhook');
    static readonly svix = Scheme.prefixed('svix');
    static readonly tailscale = Scheme.keyed('tailscale-webhook-signature', 'v1', { timestamp: 't' });
    static readonly stripe = Scheme.keyed('stripe-signature', 'v1', { timestamp: 't' });
    static readonly github = Scheme.keyed('x-hub-signature-256', 'sha256', { idHeader: 'x-github-delivery' });
    static readonly slack = Scheme.#symmetric({
        signatureHeader: 'x-slack-signature',
        id: undefined,
        timestamp: Scheme.Timestamp.Header({ name: 'x-slack-request-timestamp' }),
        delimiters: { separator: ',', valueSeparator: '=' },
        content: { separator: ':', prefix: 'v0' },
        encoding: Hex,
        challenge: undefined,
        loader: new SymmetricKey({ algorithm: Mac.hmacSha256, label: 'v0' }),
    });
    static readonly shopify = Scheme.#symmetric({
        signatureHeader: 'x-shopify-hmac-sha256',
        id: { header: 'x-shopify-webhook-id', signed: false },
        timestamp: undefined,
        delimiters: undefined,
        content: undefined,
        encoding: Base64,
        challenge: undefined,
        loader: new SymmetricKey({ algorithm: Mac.hmacSha256, label: '' }),
    });
    static readonly linear = Scheme.#symmetric({
        signatureHeader: 'linear-signature',
        id: { header: 'linear-delivery', signed: false },
        timestamp: undefined,
        delimiters: undefined,
        content: undefined,
        encoding: Hex,
        challenge: undefined,
        loader: new SymmetricKey({ algorithm: Mac.hmacSha256, label: '' }),
    });
    static readonly discord = Scheme.#make({
        signatureHeader: 'x-signature-ed25519',
        id: undefined,
        timestamp: Scheme.Timestamp.Header({ name: 'x-signature-timestamp' }),
        delimiters: undefined,
        content: { separator: '' },
        encoding: Hex,
        challenge: undefined,
        loader: discordKey,
    });

    static #symmetric(
        fields: Omit<ConstructorParameters<typeof Scheme<never, CryptoError.CryptoError, Mac.Mac, Redacted.Redacted<string> | Mac.Key>>[0], 'loader'> & {
            readonly loader: SymmetricKey;
        },
    ): Scheme<never, CryptoError.CryptoError, Mac.Mac, Redacted.Redacted<string> | Mac.Key> {
        return new Scheme<never, CryptoError.CryptoError, Mac.Mac, Redacted.Redacted<string> | Mac.Key>(fields);
    }

    static #make<ESecret = never, ESign = never, R = never, K = never>(
        fields: Omit<ConstructorParameters<typeof Scheme<ESecret, ESign, R, K>>[0], 'loader'> & {
            readonly loader: { readonly load: (input: K) => Effect.Effect<LoadedKey<ESign>, ESecret | CryptoError.CryptoError, R> };
        },
    ): Scheme<ESecret, ESign, R, K> {
        return new Scheme<ESecret, ESign, R, K>(fields);
    }

    // --- [KEY_GENERATION]

    static readonly generateSecret = Effect.fn('Scheme.generateSecret')(function* () {
        const random = yield* SecureRandom.SecureRandom;
        const bytes = yield* random.randomBytes(32);
        return Redacted.make(`${secretPrefix}${Base64.encode(bytes)}`);
    });

    static readonly generateKeyPair = Effect.fn('Scheme.generateKeyPair')(function* (): Effect.fn.Return<{ readonly privateKey: Redacted.Redacted<string>; readonly publicKey: string }, CryptoError.CryptoError, Signature.Signature> {
        const signer = yield* Signature.Signature;
        const { privateKey, publicKey } = yield* signer.generateKeyPair(Signature.ed25519);
        const [seed, rawPublic] = yield* Effect.all([Signature.toBytes(privateKey), Signature.toBytes(publicKey)]);
        return {
            privateKey: Redacted.make(`${privatePrefix}${Base64.encode(seed)}`),
            publicKey: `${publicPrefix}${Base64.encode(rawPublic)}`,
        };
    });

    // --- [KEYS]

    loadKey(input: K) {
        return this.loader.load(input);
    }

    // --- [WIRE]

    signingInput(id: string, timestamp: DateTime.Utc, body: Uint8Array): Uint8Array {
        const parts = [...(this.id?.signed === true ? [id] : []), ...(this.timestamp === undefined ? [] : [`${DateTime.toEpochSeconds(timestamp)}`])];
        return encodeSigningInput(this.content, parts, body);
    }

    parse(
        headers: Headers.Headers,
        body: Uint8Array,
    ): Result.Result<
        {
            readonly id: Option.Option<string>;
            readonly timestamp: Option.Option<DateTime.Utc>;
            readonly content: Uint8Array;
            readonly signatures: readonly { readonly label: string; readonly bytes: Uint8Array }[];
        },
        WebhookError
    > {
        return Result.gen(this, function* () {
            const rawHeader = yield* Result.fromOption(Headers.get(headers, this.signatureHeader), WebhookError.of({ _tag: 'Unsigned' }, this.signatureHeader));
            const { delimiters } = this;
            const entries =
                delimiters === undefined
                    ? []
                    : Array.filterMap(rawHeader.split(delimiters.separator), (part) => {
                          const split = part.indexOf(delimiters.valueSeparator);
                          return split === -1 ? Result.failVoid : Result.succeed([part.slice(0, split), part.slice(split + delimiters.valueSeparator.length)] as const);
                      });
            const signedId = this.id?.signed === true ? Option.some(yield* Result.fromOption(Headers.get(headers, this.id.header), WebhookError.of({ _tag: 'Unsigned' }, this.id.header))) : Option.none<string>();
            const timestampSource =
                this.timestamp === undefined
                    ? undefined
                    : Scheme.Timestamp.$match(this.timestamp, {
                          Header: ({ name }) => ({ subject: name, entry: undefined, value: Headers.get(headers, name) }),
                          Entry: ({ name }) => ({ subject: this.signatureHeader, entry: name, value: Option.fromUndefinedOr(entries.findLast(([label]) => label === name)?.[1]) }),
                      });
            const parsedTimestamp =
                timestampSource === undefined
                    ? undefined
                    : yield* Result.flatMap(Result.fromOption(timestampSource.value, WebhookError.of({ _tag: 'Unsigned' }, timestampSource.subject)), (raw) =>
                          Result.mapBoth(Schema.decodeResult(epochSeconds)(raw), {
                              onSuccess: (utc) => ({ raw, utc }),
                              onFailure: WebhookError.of({ _tag: 'Unsigned' }, timestampSource.subject),
                          }),
                      );
            const signatures =
                delimiters === undefined
                    ? Result.match(this.encoding.decode(rawHeader), {
                          onSuccess: (bytes) => [{ label: '', bytes }],
                          onFailure: Function.constant([]),
                      })
                    : Array.filterMap(entries, ([label, value]) => (label === timestampSource?.entry ? Result.failVoid : Result.mapBoth(this.encoding.decode(value), { onSuccess: (bytes) => ({ label, bytes }), onFailure: Function.constVoid })));
            const content = encodeSigningInput(this.content, [...Option.toArray(signedId), ...(parsedTimestamp === undefined ? [] : [parsedTimestamp.raw])], body);
            return {
                id: signedId,
                timestamp: parsedTimestamp === undefined ? Option.none() : Option.some(parsedTimestamp.utc),
                content,
                signatures,
            };
        });
    }

    formatHeaders(id: string, timestamp: DateTime.Utc, signatures: readonly { readonly label: string; readonly bytes: Uint8Array }[]): Headers.Headers {
        const seconds = `${DateTime.toEpochSeconds(timestamp)}`;
        const { delimiters } = this;
        const timestampHeaders: readonly (readonly [string, string])[] = this.timestamp?._tag === 'Header' ? [[this.timestamp.name, seconds]] : [];
        const inlineTimestamp = this.timestamp?._tag === 'Entry' && delimiters !== undefined ? [`${this.timestamp.name}${delimiters.valueSeparator}${seconds}`] : [];
        const headerValue =
            delimiters === undefined
                ? Option.match(Array.head(signatures), { onNone: Function.constant(''), onSome: ({ bytes }) => this.encoding.encode(bytes) })
                : [...inlineTimestamp, ...signatures.map(({ label, bytes }) => `${label}${delimiters.valueSeparator}${this.encoding.encode(bytes)}`)].join(delimiters.separator);
        const idHeaders: readonly (readonly [string, string])[] = this.id === undefined ? [] : [[this.id.header, id]];
        return Headers.fromInput([...idHeaders, ...timestampHeaders, [this.signatureHeader, headerValue]]);
    }

    // --- [PROTOCOL]

    signMessage(keys: Array.NonEmptyReadonlyArray<{ readonly label: string; readonly sign: (content: Uint8Array) => Effect.Effect<Uint8Array, ESign> }>, input: SignInput): Effect.Effect<Headers.Headers, ESign> {
        return Effect.gen({ self: this }, function* () {
            const content = this.signingInput(input.id, input.now, input.body);
            const raw = yield* Effect.forEach(keys, (key) => key.sign(content));
            return this.formatHeaders(
                input.id,
                input.now,
                Array.zipWith(keys, raw, ({ label }, bytes) => ({ label, bytes })),
            );
        });
    }

    verifyMessage(keys: Array.NonEmptyReadonlyArray<{ readonly label: string; readonly verify: (signature: Uint8Array, content: Uint8Array) => Effect.Effect<boolean, CryptoError.CryptoError> }>, input: VerifyInput): Effect.Effect<{ readonly id: Option.Option<string> }, CryptoError.CryptoError | WebhookError> {
        return Effect.gen({ self: this }, function* () {
            const parsed = yield* Effect.fromResult(this.parse(input.headers, input.body));
            const candidates = Array.flatMap(keys, (key) => parsed.signatures.filter(({ label }) => label === key.label).map(({ bytes }) => [key, bytes] as const));
            const matched = yield* Effect.findFirst(candidates, ([key, bytes]) => key.verify(bytes, parsed.content));
            yield* Effect.fromOption(matched, WebhookError.of({ _tag: 'Mismatch' }, this.signatureHeader));
            if (Option.isSome(parsed.timestamp)) {
                const skew = Duration.abs(DateTime.distance(input.now, parsed.timestamp.value));
                if (Duration.isGreaterThan(skew, input.tolerance)) {
                    return yield* WebhookError.of({ _tag: 'Stale', skew }, this.signatureHeader)();
                }
            }
            return { id: parsed.id };
        });
    }

    // --- [CHALLENGE]

    signChallenge(secret: K, challenge: string): Effect.Effect<string, ESecret | CryptoError.CryptoError | Cause.IllegalArgumentError, R | Mac.Mac> {
        return Effect.gen({ self: this }, function* () {
            const label = yield* Effect.fromOption(Option.fromUndefinedOr(this.challenge), () => new Cause.IllegalArgumentError(`${this.signatureHeader}: scheme does not define an endpoint verification challenge`));
            const loaded = yield* this.loadKey(secret);
            const endpointKey = yield* Effect.fromOption(loaded.challengeKey, () => new Cause.IllegalArgumentError(`${this.signatureHeader}: key cannot derive endpoint verification challenge`));
            const [mac, rootKey] = yield* Effect.all([Mac.Mac, Mac.key(Mac.hmacSha256, endpointKey)]);
            const derived = yield* mac.sign(rootKey, challengeDomain);
            const verificationKey = yield* Mac.key(Mac.hmacSha256, derived);
            const tag = yield* mac.sign(verificationKey, encoder.encode(challenge));
            return `${label},${Base64.encode(tag)}`;
        });
    }

    verifyChallenge(secrets: Array.NonEmptyReadonlyArray<K>, challenge: string, header: string): Effect.Effect<void, ESecret | CryptoError.CryptoError | Cause.IllegalArgumentError | WebhookError, R | Mac.Mac> {
        if (this.challenge === undefined) {
            return new Cause.IllegalArgumentError(`${this.signatureHeader}: scheme does not define an endpoint verification challenge`);
        }
        if (!String.isNonEmpty(header)) {
            return WebhookError.of({ _tag: 'Unsigned' }, 'webhook-verification-response')();
        }
        return Effect.flatMap(
            Effect.forEach(secrets, (secret) => this.signChallenge(secret, challenge)),
            (expected) => {
                const received = encoder.encode(header);
                return expected.some((candidate) => Mac.timingSafeEqual(received, encoder.encode(candidate))) ? Effect.void : WebhookError.of({ _tag: 'Mismatch' }, 'webhook-verification-response')();
            },
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeBase64Key = <Key, ResultKey, E1, E2, R1, R2>(raw: string, importKey: (bytes: Uint8Array) => Effect.Effect<Key, E1, R1>, finish: (key: Key) => Effect.Effect<ResultKey, E2, R2>) => Effect.fromResult(Base64.decode(raw)).pipe(Effect.flatMap(importKey), Effect.flatMap(finish));

const loadMacKey = Effect.fnUntraced(function* (label: string, key: Mac.Key) {
    const [mac, challengeKey] = yield* Effect.all([Mac.Mac, Effect.option(Mac.toBytes(key))]);
    return {
        label,
        canSign: true,
        sign: (content: Uint8Array) => mac.sign(key, content),
        verify: (signature: Uint8Array, content: Uint8Array) => mac.verify(key, signature, content),
        challengeKey,
    };
});

const loadEd25519Key = Effect.fnUntraced(function* <RHash = never>(label: string, input: Signature.PrivateKey<Signature.Ed25519> | Signature.PublicKey<Signature.Ed25519>, resolveDigest: Effect.Effect<Option.Option<Digest.Digest['Service']>, never, RHash>, endpointId?: string) {
    const [signer, digest] = yield* Effect.all([Signature.Signature, resolveDigest]);
    const hash = Option.match(digest, {
        onNone: () => Effect.succeed<Uint8Array>,
        onSome: (service) => (content: Uint8Array) => service.digest(Digest.sha256, content),
    });
    const isPrivate = Signature.isPrivateKey(input);
    const publicKey = isPrivate ? yield* signer.publicKeyOf(input) : input;
    const challengeKey = endpointId === undefined ? Option.none<Uint8Array>() : Option.map(yield* Effect.option(Signature.toBytes(publicKey)), (raw) => Bytes.concat([raw, encoder.encode(`.${endpointId}`)]));
    const sign = isPrivate ? (content: Uint8Array): Effect.Effect<Uint8Array, CryptoError.CryptoError | Cause.IllegalArgumentError> => Effect.flatMap(hash(content), (data) => signer.sign(input, data)) : () => new Cause.IllegalArgumentError('public key: verifies alone, sign with a shared secret or private key');
    const verify = (signature: Uint8Array, content: Uint8Array) => Effect.flatMap(hash(content), (data) => signer.verify(publicKey, signature, data));
    return { label, canSign: isPrivate, sign, verify, challengeKey };
});

const encodeSigningInput = (content: { readonly separator: string; readonly prefix?: string } | undefined, parts: readonly string[], body: Uint8Array): Uint8Array => {
    if (content === undefined) {
        return body;
    }
    const segments = content.prefix === undefined ? parts : [content.prefix, ...parts];
    return Array.isReadonlyArrayNonEmpty(segments) ? Bytes.concat([encoder.encode(`${segments.join(content.separator)}${content.separator}`), body]) : body;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scheme };
