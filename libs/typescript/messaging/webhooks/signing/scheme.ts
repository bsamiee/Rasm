import { Array, Bytes, Cause, Data, DateTime, Duration, Effect, Function, Option, Redacted, Result, Schema, SchemaGetter, String, Struct } from 'effect';
import { type CryptoError, Digest, Mac, SecureRandom, Signature } from 'effect/crypto';
import { Base64, type EncodingError, Hex } from 'effect/encoding';
import { Headers } from 'effect/http';
import { WebhookError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const challengeDomain = encoder.encode('wev-v1');
const publicKeySignError = new Cause.IllegalArgumentError('public key: verifies alone, sign with a shared secret or private key');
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
        if (text.startsWith('whsk_')) {
            return Effect.fromResult(Base64.decode(text.slice(5))).pipe(
                Effect.flatMap((bytes) => Signature.privateKey(Signature.ed25519, bytes)),
                Effect.flatMap((key) => loadEd25519Key('v2a', key, withSha256, this.endpointId)),
            );
        }
        const raw = text.startsWith('whpk_') ? text.slice(5) : text;
        return Effect.fromResult(Base64.decode(raw)).pipe(
            Effect.flatMap((bytes) => Signature.publicKey(Signature.ed25519, bytes)),
            Effect.flatMap((key) => loadEd25519Key('v2a', key, withSha256, this.endpointId)),
        );
    }
}

const standardKey = {
    load: (input: Redacted.Redacted<string> | Mac.Key | Signature.PrivateKey<Signature.Ed25519> | Signature.PublicKey<Signature.Ed25519>) => {
        if (Mac.isKey(input)) {
            return loadMacKey('v1', input);
        }
        if (!Redacted.isRedacted(input)) {
            return loadEd25519Key('v1a', input, Effect.succeedNone);
        }
        const text = Redacted.value(input);
        if (text.startsWith('whsk_')) {
            return Effect.fromResult(Base64.decode(text.slice(5))).pipe(
                Effect.flatMap((bytes) => Signature.privateKey(Signature.ed25519, bytes)),
                Effect.flatMap((key) => loadEd25519Key('v1a', key, Effect.succeedNone)),
            );
        }
        if (text.startsWith('whpk_')) {
            return Effect.fromResult(Base64.decode(text.slice(5))).pipe(
                Effect.flatMap((bytes) => Signature.publicKey(Signature.ed25519, bytes)),
                Effect.flatMap((key) => loadEd25519Key('v1a', key, Effect.succeedNone)),
            );
        }
        const raw = text.startsWith('whsec_') ? text.slice(6) : text;
        return Effect.fromResult(Base64.decode(raw)).pipe(
            Effect.flatMap((bytes) => Mac.key(Mac.hmacSha256, bytes)),
            Effect.flatMap((key) => loadMacKey('v1', key)),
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
        new Scheme<EncodingError.EncodingError, CryptoError.CryptoError | Cause.IllegalArgumentError, Mac.Mac | Signature.Signature, Redacted.Redacted<string> | Mac.Key | Signature.PrivateKey<Signature.Ed25519> | Signature.PublicKey<Signature.Ed25519>>({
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
        return new Scheme<EncodingError.EncodingError, CryptoError.CryptoError | Cause.IllegalArgumentError, Signature.Signature | Digest.Digest, Redacted.Redacted<string> | Signature.PrivateKey<Signature.Ed25519> | Signature.PublicKey<Signature.Ed25519>>({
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
        new Scheme<never, CryptoError.CryptoError, Mac.Mac, Redacted.Redacted<string> | Mac.Key>({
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
    static readonly slack = new Scheme<never, CryptoError.CryptoError, Mac.Mac, Redacted.Redacted<string> | Mac.Key>({
        signatureHeader: 'x-slack-signature',
        id: undefined,
        timestamp: Scheme.Timestamp.Header({ name: 'x-slack-request-timestamp' }),
        delimiters: { separator: ',', valueSeparator: '=' },
        content: { separator: ':', prefix: 'v0' },
        encoding: Hex,
        challenge: undefined,
        loader: new SymmetricKey({ algorithm: Mac.hmacSha256, label: 'v0' }),
    });
    static readonly shopify = new Scheme<never, CryptoError.CryptoError, Mac.Mac, Redacted.Redacted<string> | Mac.Key>({
        signatureHeader: 'x-shopify-hmac-sha256',
        id: { header: 'x-shopify-webhook-id', signed: false },
        timestamp: undefined,
        delimiters: undefined,
        content: undefined,
        encoding: Base64,
        challenge: undefined,
        loader: new SymmetricKey({ algorithm: Mac.hmacSha256, label: '' }),
    });
    static readonly linear = new Scheme<never, CryptoError.CryptoError, Mac.Mac, Redacted.Redacted<string> | Mac.Key>({
        signatureHeader: 'linear-signature',
        id: { header: 'linear-delivery', signed: false },
        timestamp: undefined,
        delimiters: undefined,
        content: undefined,
        encoding: Hex,
        challenge: undefined,
        loader: new SymmetricKey({ algorithm: Mac.hmacSha256, label: '' }),
    });
    static readonly discord = new Scheme<EncodingError.EncodingError, CryptoError.CryptoError | Cause.IllegalArgumentError, Signature.Signature, Redacted.Redacted<string> | Signature.PrivateKey<Signature.Ed25519> | Signature.PublicKey<Signature.Ed25519>>({
        signatureHeader: 'x-signature-ed25519',
        id: undefined,
        timestamp: Scheme.Timestamp.Header({ name: 'x-signature-timestamp' }),
        delimiters: undefined,
        content: { separator: '' },
        encoding: Hex,
        challenge: undefined,
        loader: discordKey,
    });

    // --- [KEYGEN]

    static readonly generateSecret = Effect.fn('Scheme.generateSecret')(function* () {
        const random = yield* SecureRandom.SecureRandom;
        const bytes = yield* random.randomBytes(32);
        return Redacted.make(`whsec_${Base64.encode(bytes)}`);
    });

    static readonly generateKeyPair = Effect.fn('Scheme.generateKeyPair')(function* (): Effect.fn.Return<{ readonly privateKey: Redacted.Redacted<string>; readonly publicKey: string }, CryptoError.CryptoError, Signature.Signature> {
        const signer = yield* Signature.Signature;
        const { privateKey, publicKey } = yield* signer.generateKeyPair(Signature.ed25519);
        const [seed, rawPublic] = yield* Effect.all([Signature.toBytes(privateKey), Signature.toBytes(publicKey)]);
        return {
            privateKey: Redacted.make(`whsk_${Base64.encode(seed)}`),
            publicKey: `whpk_${Base64.encode(rawPublic)}`,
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
            const timestampSource = Option.map(
                Option.fromUndefinedOr(this.timestamp),
                Scheme.Timestamp.$match({
                    Header: ({ name }) => ({ subject: name, entry: undefined, value: Headers.get(headers, name) }),
                    Entry: ({ name }) => ({ subject: this.signatureHeader, entry: name, value: Option.fromUndefinedOr(entries.findLast(([label]) => label === name)?.[1]) }),
                }),
            );
            const timestampEntry = timestampSource.pipe(Option.map(Struct.get('entry')), Option.getOrUndefined);
            const timestampSubject = timestampSource.pipe(
                Option.map(Struct.get('subject')),
                Option.getOrElse(() => this.signatureHeader),
            );
            const signedId = yield* Result.transposeMapOption(
                Option.filter(Option.fromUndefinedOr(this.id), ({ signed }) => signed),
                ({ header }) => Result.fromOption(Headers.get(headers, header), WebhookError.of({ _tag: 'Unsigned' }, header)),
            );
            const rawTimestamp = yield* Result.transposeMapOption(timestampSource, ({ subject, value }) => Result.fromOption(value, WebhookError.of({ _tag: 'Unsigned' }, subject)));
            const timestamp = yield* Result.transposeMapOption(rawTimestamp, (raw) => Result.mapError(Schema.decodeResult(epochSeconds)(raw), WebhookError.of({ _tag: 'Unsigned' }, timestampSubject)));
            const signatures =
                this.delimiters === undefined
                    ? Result.match(this.encoding.decode(rawHeader), {
                          onSuccess: (bytes) => [{ label: '', bytes }],
                          onFailure: Function.constant([]),
                      })
                    : Array.filterMap(entries, ([label, value]) => (label === timestampEntry ? Result.failVoid : Result.mapBoth(this.encoding.decode(value), { onSuccess: (bytes) => ({ label, bytes }), onFailure: Function.constVoid })));
            const content = encodeSigningInput(this.content, [...Option.toArray(signedId), ...Option.toArray(rawTimestamp)], body);
            return { id: signedId, timestamp, content, signatures };
        });
    }

    formatHeaders(id: string, timestamp: DateTime.Utc, signatures: readonly { readonly label: string; readonly bytes: Uint8Array }[]): Headers.Headers {
        const seconds = `${DateTime.toEpochSeconds(timestamp)}`;
        const { delimiters } = this;
        const { inline, headers: timestampHeaders } = Option.match(Option.fromUndefinedOr(this.timestamp), {
            onNone: (): { readonly inline: readonly string[]; readonly headers: readonly (readonly [string, string])[] } => ({ inline: [], headers: [] }),
            onSome: Scheme.Timestamp.$match({
                Header: ({ name }) => ({ inline: [], headers: [[name, seconds] as const] }),
                Entry: ({ name }) => ({ inline: delimiters === undefined ? [] : [`${name}${delimiters.valueSeparator}${seconds}`], headers: [] }),
            }),
        });
        const headerValue =
            delimiters === undefined ? Option.match(Array.head(signatures), { onNone: Function.constant(''), onSome: ({ bytes }) => this.encoding.encode(bytes) }) : [...inline, ...signatures.map(({ label, bytes }) => `${label}${delimiters.valueSeparator}${this.encoding.encode(bytes)}`)].join(delimiters.separator);
        const idHeaders: readonly (readonly [string, string])[] = this.id === undefined ? [] : [[this.id.header, id]];
        return Headers.fromInput([...idHeaders, ...timestampHeaders, [this.signatureHeader, headerValue]]);
    }

    // --- [PROTOCOL]

    signMessage(
        keys: Array.NonEmptyReadonlyArray<{ readonly label: string; readonly sign: (content: Uint8Array) => Effect.Effect<Uint8Array, ESign> }>,
        input: {
            readonly id: string;
            readonly method: string;
            readonly url: string;
            readonly headers: Headers.Headers;
            readonly body: Uint8Array;
            readonly now: DateTime.Utc;
        },
    ): Effect.Effect<Headers.Headers, ESign> {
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

    verifyMessage(
        keys: Array.NonEmptyReadonlyArray<{ readonly label: string; readonly verify: (signature: Uint8Array, content: Uint8Array) => Effect.Effect<boolean, CryptoError.CryptoError> }>,
        input: {
            readonly method: string;
            readonly url: string;
            readonly headers: Headers.Headers;
            readonly body: Uint8Array;
            readonly now: DateTime.Utc;
            readonly tolerance: Duration.Duration;
        },
    ): Effect.Effect<{ readonly id: Option.Option<string> }, CryptoError.CryptoError | WebhookError> {
        return Effect.gen({ self: this }, function* () {
            const parsed = yield* Effect.fromResult(this.parse(input.headers, input.body));
            const candidates = Array.filter(Array.cartesian(keys, parsed.signatures), ([key, { label }]) => key.label === label);
            const matched = yield* Effect.findFirst(candidates, ([key, { bytes }]) => key.verify(bytes, parsed.content));
            yield* Effect.fromOption(matched, WebhookError.of({ _tag: 'Mismatch' }, this.signatureHeader));
            yield* parsed.timestamp.pipe(
                Option.map((signed) => Duration.abs(DateTime.distance(input.now, signed))),
                Option.filter(Duration.isGreaterThan(input.tolerance)),
                Option.map((skew) => WebhookError.of({ _tag: 'Stale', skew }, this.signatureHeader)()),
                Effect.transposeOption,
            );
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
        return Effect.gen({ self: this }, function* () {
            yield* Effect.when(WebhookError.of({ _tag: 'Unsigned' }, 'webhook-verification-response')(), Effect.succeed(!String.isNonEmpty(header)));
            const expected = yield* Effect.forEach(secrets, (secret) => this.signChallenge(secret, challenge));
            const received = encoder.encode(header);
            yield* Effect.when(WebhookError.of({ _tag: 'Mismatch' }, 'webhook-verification-response')(), Effect.succeed(!expected.some((candidate) => Mac.timingSafeEqual(received, encoder.encode(candidate)))));
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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

const hashContent = (digest: Option.Option<Digest.Digest['Service']>, content: Uint8Array) =>
    Option.match(digest, {
        onNone: () => Effect.succeed(content),
        onSome: (service) => service.digest(Digest.sha256, content),
    });

const loadEd25519Key = Effect.fnUntraced(function* <RHash = never>(label: string, input: Signature.PrivateKey<Signature.Ed25519> | Signature.PublicKey<Signature.Ed25519>, resolveDigest: Effect.Effect<Option.Option<Digest.Digest['Service']>, never, RHash>, endpointId?: string) {
    const [signer, digest] = yield* Effect.all([Signature.Signature, resolveDigest]);
    const isPrivate = Signature.isPrivateKey(input);
    const publicKey = isPrivate ? yield* signer.publicKeyOf(input) : input;
    const rawPublic = endpointId === undefined ? Option.none<Uint8Array>() : yield* Effect.option(Signature.toBytes(publicKey));
    const challengeKey = endpointId === undefined ? Option.none<Uint8Array>() : Option.map(rawPublic, (raw) => Bytes.concat([raw, encoder.encode(`.${endpointId}`)]));
    const sign = (content: Uint8Array): Effect.Effect<Uint8Array, CryptoError.CryptoError | Cause.IllegalArgumentError> => (Signature.isPrivateKey(input) ? Effect.flatMap(hashContent(digest, content), (data) => signer.sign(input, data)) : publicKeySignError);
    const verify = (signature: Uint8Array, content: Uint8Array) => Effect.flatMap(hashContent(digest, content), (data) => signer.verify(publicKey, signature, data));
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
