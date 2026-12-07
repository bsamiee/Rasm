import { Array, Boolean, Bytes, Cause, Data, DateTime, Duration, Effect, Function, Match, Option, Predicate, Redacted, Result, Schema, SchemaGetter, String, Struct } from 'effect';
import { CryptoError, Digest, Mac, SecureRandom, Signature } from 'effect/crypto';
import { Base64, type EncodingError, Hex } from 'effect/encoding';
import { Headers } from 'effect/http';
import type { Endpoint } from '#/endpoint';
import { WebhookError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type Ed25519Key = Signature.PrivateKey<Signature.Ed25519> | Signature.PublicKey<Signature.Ed25519>;
interface ByteEncoding {
    readonly encode: (bytes: Uint8Array) => string;
    readonly decode: (text: string) => Result.Result<Uint8Array, EncodingError.EncodingError>;
}
interface LoadedKey<ESign> {
    readonly label: string;
    readonly canSign: boolean;
    readonly sign: (content: Uint8Array) => Effect.Effect<Uint8Array, ESign>;
    readonly verify: (signature: Uint8Array, content: Uint8Array) => Effect.Effect<boolean, CryptoError.CryptoError>;
    readonly challenge: ((label: string, value: string) => Effect.Effect<string, CryptoError.CryptoError>) | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8');
const challengeDomain = encoder.encode('wev-v1');
const prefixes = { secret: 'whsec_', private: 'whsk_', public: 'whpk_' } as const;
const utf8Encoding: ByteEncoding = { encode: (bytes) => decoder.decode(bytes), decode: (text) => Result.succeed(encoder.encode(text)) };

// --- [MODELS] --------------------------------------------------------------------------

class SymmetricKey extends Data.Class<{ readonly algorithm: Mac.Algorithm; readonly label: string }> {
    load(input: Redacted.Redacted<string> | Mac.Key) {
        return loadMacKey(this.label, this.algorithm, Mac.isKey(input) ? input : Mac.key(this.algorithm, encoder.encode(Redacted.value(input))));
    }
}

const tokenKey = {
    load: (input: Redacted.Redacted<string>): Effect.Effect<LoadedKey<never>, CryptoError.CryptoError> => {
        const value = Redacted.value(input);
        return Boolean.match(String.isNonEmpty(value), {
            onFalse: () => new CryptoError.CryptoError({ module: 'Mac', method: 'key', reason: new CryptoError.InvalidKey({ description: 'token secret must be non-empty' }) }),
            onTrue: () => {
                const bytes = encoder.encode(value);
                return Effect.succeed({ label: '', canSign: true, sign: Function.constant(Effect.succeed(bytes)), verify: (signature) => Effect.succeed(Mac.timingSafeEqual(signature, bytes)), challenge: undefined });
            },
        });
    },
};

const standardKey = {
    load: (input: Redacted.Redacted<string> | Mac.Key | Ed25519Key): Effect.Effect<LoadedKey<CryptoError.CryptoError | Cause.IllegalArgumentError>, EncodingError.EncodingError | CryptoError.CryptoError, Mac.Mac | Signature.Signature> =>
        Match.value(input).pipe(
            Match.when(Mac.isKey, (macKey) => loadMacKey('v1', Mac.hmacSha256, macKey)),
            Match.when(Redacted.isRedacted, (secret) => {
                const text = Redacted.value(secret);
                return Boolean.match(text.startsWith(prefixes.private) || text.startsWith(prefixes.public), {
                    onTrue: () => loadEd25519Key('v1a', decodePrefixedEd25519(text), Effect.succeedNone),
                    onFalse: () =>
                        loadMacKey(
                            'v1',
                            Mac.hmacSha256,
                            Base64.decode(stripPrefix(text, prefixes.secret)).pipe(
                                Effect.fromResult,
                                Effect.flatMap((bytes) => Mac.key(Mac.hmacSha256, bytes)),
                            ),
                        ),
                });
            }),
            Match.orElse((ed25519Key) => loadEd25519Key('v1a', ed25519Key, Effect.succeedNone)),
        ),
};

const discordKey = {
    load: (input: Redacted.Redacted<string> | Ed25519Key) => {
        const key = Redacted.isRedacted(input)
            ? input.pipe(
                  Redacted.value,
                  Hex.decode,
                  Effect.fromResult,
                  Effect.flatMap((bytes) => Signature.publicKey(Signature.ed25519, bytes)),
              )
            : input;
        return loadEd25519Key('', key, Effect.succeedNone);
    },
};

class Scheme<out ESecret = EncodingError.EncodingError, out ESign = CryptoError.CryptoError | Cause.IllegalArgumentError, out R = Mac.Mac | Signature.Signature, in K = Redacted.Redacted<string> | Mac.Key | Ed25519Key> extends Data.Class<{
    readonly signatureHeader: string;
    readonly id?: { readonly header: string; readonly signed: boolean } | undefined;
    readonly timestamp?: Data.TaggedEnum<{ Header: { readonly name: string }; Entry: { readonly name: string } }> | undefined;
    readonly delimiters?: { readonly separator: string; readonly valueSeparator: string } | undefined;
    readonly content?: { readonly separator: string; readonly prefix?: string } | undefined;
    readonly encoding: ByteEncoding;
    readonly challenge?: string | undefined;
    readonly token?: { readonly prefix?: string | undefined; readonly queryParam?: string | undefined } | undefined;
    readonly loader: {
        readonly load: (input: K) => Effect.Effect<LoadedKey<ESign>, ESecret | CryptoError.CryptoError, R>;
    };
}> {
    // --- [CONSTRUCTORS]

    static readonly Timestamp = Data.taggedEnum<NonNullable<Scheme['timestamp']>>();

    static readonly prefixed = (prefix: string) =>
        new Scheme({
            signatureHeader: `${prefix}-signature`,
            id: { header: `${prefix}-id`, signed: true },
            timestamp: Scheme.Timestamp.Header({ name: `${prefix}-timestamp` }),
            delimiters: { separator: ' ', valueSeparator: ',' },
            content: { separator: '.' },
            encoding: Base64,
            challenge: 'v1',
            loader: standardKey,
        });

    static readonly standardAsymmetric = (endpointId: string) =>
        Boolean.match(String.isNonEmpty(endpointId) && !endpointId.includes('.'), {
            onTrue: () => new Scheme({ ...Scheme.standard, content: { separator: '.', prefix: endpointId }, challenge: 'v2a', loader: new PrehashedEd25519Key({ endpointId }) }),
            onFalse: () => {
                throw new Cause.IllegalArgumentError('endpointId must be non-empty and must not contain "."');
            },
        });

    static readonly keyed = (
        signatureHeader: string,
        label: string,
        options: {
            readonly timestamp?: string | undefined;
            readonly idHeader?: string | undefined;
            readonly algorithm?: Mac.Algorithm | undefined;
            readonly separator?: string | undefined;
            readonly contentSeparator?: string | undefined;
        } = {},
    ) =>
        new Scheme<never, CryptoError.CryptoError, Mac.Mac, Redacted.Redacted<string> | Mac.Key>({
            signatureHeader,
            id: options.idHeader === undefined ? undefined : { header: options.idHeader, signed: false },
            timestamp: options.timestamp === undefined ? undefined : Scheme.Timestamp.Entry({ name: options.timestamp }),
            delimiters: { separator: options.separator ?? ',', valueSeparator: '=' },
            content: options.timestamp === undefined ? undefined : { separator: options.contentSeparator ?? '.' },
            encoding: Hex,
            loader: new SymmetricKey({ algorithm: options.algorithm ?? Mac.hmacSha256, label }),
        });

    static readonly raw = (signatureHeader: string, options: { readonly algorithm?: Mac.Algorithm | undefined; readonly encoding?: ByteEncoding | undefined; readonly idHeader?: string | undefined } = {}) =>
        new Scheme<never, CryptoError.CryptoError, Mac.Mac, Redacted.Redacted<string> | Mac.Key>({
            signatureHeader,
            id: options.idHeader === undefined ? undefined : { header: options.idHeader, signed: false },
            encoding: options.encoding ?? Hex,
            loader: new SymmetricKey({ algorithm: options.algorithm ?? Mac.hmacSha256, label: '' }),
        });

    static readonly token = (signatureHeader: string, options: { readonly prefix?: string | undefined; readonly idHeader?: string | undefined; readonly queryParam?: string | undefined } = {}) =>
        new Scheme<never, never, never, Redacted.Redacted<string>>({
            signatureHeader,
            id: options.idHeader === undefined ? undefined : { header: options.idHeader, signed: false },
            encoding: utf8Encoding,
            token: { prefix: options.prefix, queryParam: options.queryParam },
            loader: tokenKey,
        });

    static readonly standard = Scheme.prefixed('webhook');
    static readonly svix = Scheme.prefixed('svix');
    static readonly bearer = Scheme.token('authorization', { prefix: 'Bearer ', queryParam: 'access_token' });
    static readonly cloudflare = Scheme.token('cf-webhook-auth');
    static readonly cloudflareStream = Scheme.keyed('webhook-signature', 'sig1', { timestamp: 'time' });
    static readonly tailscale = Scheme.keyed('tailscale-webhook-signature', 'v1', { timestamp: 't' });
    static readonly stripe = Scheme.keyed('stripe-signature', 'v1', { timestamp: 't' });
    static readonly github = Scheme.keyed('x-hub-signature-256', 'sha256', { idHeader: 'x-github-delivery' });
    static readonly gitlab = Scheme.token('x-gitlab-token', { idHeader: 'x-gitlab-event-uuid' });
    static readonly doppler = Scheme.keyed('x-doppler-signature', 'sha256');
    static readonly paddle = Scheme.keyed('paddle-signature', 'h1', { timestamp: 'ts', separator: ';', contentSeparator: ':' });
    static readonly shopify = Scheme.raw('x-shopify-hmac-sha256', { encoding: Base64, idHeader: 'x-shopify-webhook-id' });
    static readonly linear = Scheme.raw('linear-signature', { idHeader: 'linear-delivery' });
    static readonly pulumi = Scheme.raw('pulumi-webhook-signature', { idHeader: 'pulumi-webhook-id' });
    static readonly vercel = Scheme.raw('x-vercel-signature', { algorithm: Mac.hmacSha1 });
    static readonly slack = new Scheme<never, CryptoError.CryptoError, Mac.Mac, Redacted.Redacted<string> | Mac.Key>({
        ...Scheme.keyed('x-slack-signature', 'v0'),
        timestamp: Scheme.Timestamp.Header({ name: 'x-slack-request-timestamp' }),
        content: { separator: ':', prefix: 'v0' },
    });
    static readonly discord = new Scheme({
        ...Scheme.raw('x-signature-ed25519'),
        timestamp: Scheme.Timestamp.Header({ name: 'x-signature-timestamp' }),
        content: { separator: '' },
        loader: discordKey,
    });

    // --- [KEY_GENERATION]

    static readonly generateSecret = Effect.fn('Scheme.generateSecret')(function* () {
        const random = yield* SecureRandom.SecureRandom;
        return Redacted.make(`${prefixes.secret}${Base64.encode(yield* random.randomBytes(32))}`);
    });

    static readonly generateKeyPair = Effect.fn('Scheme.generateKeyPair')(function* () {
        const signer = yield* Signature.Signature;
        const { privateKey, publicKey } = yield* signer.generateKeyPair(Signature.ed25519);
        const [seed, rawPublic] = yield* Effect.all([Signature.toBytes(privateKey), Signature.toBytes(publicKey)]);
        return { privateKey: Redacted.make(`${prefixes.private}${Base64.encode(seed)}`), publicKey: `${prefixes.public}${Base64.encode(rawPublic)}` };
    });

    // --- [KEYS]

    loadKey(input: K) {
        return this.loader.load(input);
    }

    // --- [WIRE]

    signingInput(id: string, timestamp: DateTime.Utc, body: Uint8Array) {
        const parts = [...(this.id?.signed === true ? [id] : []), ...(this.timestamp === undefined ? [] : [`${DateTime.toEpochSeconds(timestamp)}`])];
        return encodeSigningInput(this.content, parts, body);
    }

    parse(headers: Headers.Headers, body: Uint8Array, url?: string) {
        const headerValue = Headers.get(headers, this.signatureHeader);
        const queryParam = this.token?.queryParam;
        return Option.isNone(headerValue) && queryParam !== undefined && url !== undefined
            ? Option.fromNullishOr(URL.parse(url, 'https://webhook.local')?.searchParams.get(queryParam)).pipe(
                  Option.filter(String.isNonEmpty),
                  Result.fromOption(WebhookError.of({ _tag: 'Unsigned' }, this.signatureHeader)),
                  Result.map((rawToken) => ({ id: Option.none<string>(), timestamp: Option.none<DateTime.Utc>(), content: body, signatures: [{ label: '', bytes: encoder.encode(rawToken) }], queryAuth: true })),
              )
            : Result.gen(this, function* () {
                  const rawHeader = yield* Result.fromOption(headerValue, WebhookError.of({ _tag: 'Unsigned' }, this.signatureHeader));
                  const { delimiters } = this;
                  const prefix = this.token?.prefix;
                  const entries =
                      delimiters === undefined
                          ? [{ label: '', value: prefix === undefined || String.toLowerCase(rawHeader).startsWith(String.toLowerCase(prefix)) ? rawHeader.slice(prefix?.length ?? 0) : '' }]
                          : Array.filterMap(rawHeader.split(delimiters.separator), (part) => {
                                const split = part.indexOf(delimiters.valueSeparator);
                                return split === -1 ? Result.failVoid : Result.succeed({ label: String.trim(part.slice(0, split)), value: String.trim(part.slice(split + delimiters.valueSeparator.length)) });
                            });
                  const signedId = this.id?.signed === true ? Option.some(yield* Headers.get(headers, this.id.header).pipe(Option.filter(String.isNonEmpty), Result.fromOption(WebhookError.of({ _tag: 'Unsigned' }, this.id.header)))) : Option.none<string>();
                  const timestampField =
                      this.timestamp === undefined
                          ? undefined
                          : Scheme.Timestamp.$match(this.timestamp, {
                                Header: ({ name }) => ({ subject: name, entry: undefined, value: Headers.get(headers, name) }),
                                Entry: ({ name }) => ({ subject: this.signatureHeader, entry: name, value: Option.fromUndefinedOr(entries.findLast(({ label }) => label === name)?.value) }),
                            });
                  const rawTimestamp = timestampField === undefined ? undefined : yield* Result.fromOption(timestampField.value, WebhookError.of({ _tag: 'Unsigned' }, timestampField.subject));
                  const timestamp = rawTimestamp === undefined || timestampField === undefined ? Option.none<DateTime.Utc>() : Option.some(yield* Result.mapError(decodeEpochSeconds(rawTimestamp), WebhookError.of({ _tag: 'Unsigned' }, timestampField.subject)));
                  const content = encodeSigningInput(this.content, [...Option.toArray(signedId), ...(rawTimestamp === undefined ? [] : [rawTimestamp])], body);
                  const signatures = Array.filterMap(entries, ({ label, value }) => (label === timestampField?.entry || !String.isNonEmpty(value) ? Result.failVoid : Result.mapBoth(this.encoding.decode(value), { onSuccess: (bytes) => ({ label, bytes }), onFailure: Function.constVoid })));
                  return { id: signedId, timestamp, content, signatures, queryAuth: false };
              });
    }

    formatHeaders(id: string, timestamp: DateTime.Utc, signatures: readonly { readonly label: string; readonly bytes: Uint8Array }[]) {
        const seconds = `${DateTime.toEpochSeconds(timestamp)}`;
        const { delimiters } = this;
        const headerValue =
            delimiters === undefined
                ? Option.match(Array.head(signatures), { onNone: Function.constant(''), onSome: ({ bytes }) => `${this.token?.prefix ?? ''}${this.encoding.encode(bytes)}` })
                : [...(this.timestamp?._tag === 'Entry' ? [`${this.timestamp.name}${delimiters.valueSeparator}${seconds}`] : []), ...signatures.map(({ label, bytes }) => `${label}${delimiters.valueSeparator}${this.encoding.encode(bytes)}`)].join(delimiters.separator);
        return Headers.fromInput({
            ...(this.id === undefined ? {} : { [this.id.header]: id }),
            ...(this.timestamp?._tag === 'Header' ? { [this.timestamp.name]: seconds } : {}),
            [this.signatureHeader]: headerValue,
        });
    }

    // --- [PROTOCOL]

    signMessage(keys: Array.NonEmptyReadonlyArray<Pick<LoadedKey<ESign>, 'label' | 'sign'>>, input: Parameters<Endpoint['protocol']['signMessage']>[1]) {
        const content = this.signingInput(input.id, input.now, input.body);
        return Effect.forEach(keys, (key) => Effect.map(key.sign(content), (bytes) => ({ label: key.label, bytes }))).pipe(Effect.map((signatures) => this.formatHeaders(input.id, input.now, signatures)));
    }

    verifyMessage(keys: Array.NonEmptyReadonlyArray<Pick<LoadedKey<never>, 'label' | 'verify'>>, input: Parameters<Endpoint['protocol']['verifyMessage']>[1]): ReturnType<Endpoint['protocol']['verifyMessage']> {
        return Effect.gen({ self: this }, function* () {
            const parsed = yield* Effect.fromResult(this.parse(input.headers, input.body, input.url));
            const candidates = Array.cartesian(keys, parsed.signatures).filter(([key, { label }]) => label === key.label);
            const matched = yield* Effect.findFirst(candidates, ([key, { bytes }]) => key.verify(bytes, parsed.content));
            yield* Effect.fromOption(matched, WebhookError.of({ _tag: 'Mismatch' }, this.signatureHeader));
            const stale = parsed.timestamp.pipe(Option.map(DateTime.distance(input.now)), Option.map(Duration.abs), Option.filter(Duration.isGreaterThan(input.tolerance)));
            yield* Option.match(stale, {
                onNone: () => Effect.void,
                onSome: (skew) => WebhookError.of({ _tag: 'Stale', skew }, this.signatureHeader)(),
            });
            return parsed.queryAuth ? { id: parsed.id, queryAuth: true } : { id: parsed.id };
        });
    }

    // --- [CHALLENGE]

    get challengeResponse() {
        return this.challenge === undefined ? undefined : respondChallenge;
    }

    get verifyChallengeKeys() {
        return this.challenge === undefined ? undefined : verifyChallengeWithKeys;
    }

    signChallenge(secret: K, challenge: string): Effect.Effect<string, ESecret | CryptoError.CryptoError | Cause.IllegalArgumentError, R | Mac.Mac> {
        const label = this.challenge;
        return label === undefined
            ? unsupportedChallenge(this.signatureHeader)
            : Effect.flatMap(this.loadKey(secret), (loaded): Effect.Effect<string, CryptoError.CryptoError | Cause.IllegalArgumentError> => (loaded.challenge === undefined ? missingChallenger(this.signatureHeader) : loaded.challenge(label, challenge)));
    }

    verifyChallenge(secrets: Array.NonEmptyReadonlyArray<K>, challenge: string, header: string): Effect.Effect<void, ESecret | CryptoError.CryptoError | Cause.IllegalArgumentError | WebhookError, R | Mac.Mac> {
        const verify = this.verifyChallengeKeys;
        return verify === undefined ? unsupportedChallenge(this.signatureHeader) : Effect.forEach(secrets, (secret) => this.loadKey(secret)).pipe(Effect.flatMap((keys) => verify.call(this, keys, challenge, header)));
    }
}

class PrehashedEd25519Key extends Data.Class<{ readonly endpointId: string }> {
    load(input: Redacted.Redacted<string> | Ed25519Key) {
        return loadEd25519Key('v2a', Redacted.isRedacted(input) ? input.pipe(Redacted.value, decodePrefixedEd25519) : input, Effect.asSome(Digest.Digest), this.endpointId);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const stripPrefix = (text: string, prefix: string) => (text.startsWith(prefix) ? text.slice(prefix.length) : text);

const unsupportedChallenge = (signatureHeader: string) => new Cause.IllegalArgumentError(`${signatureHeader}: scheme does not define an endpoint verification challenge`);

const decodeEpochSeconds = Schema.decodeResult(
    Schema.String.check(Schema.isPattern(/^\d+$/u)).pipe(
        Schema.decodeTo(Schema.FiniteFromString),
        Schema.decodeTo(Schema.DateTimeUtcFromMillis, {
            decode: SchemaGetter.transform((seconds) => seconds * 1000),
            encode: SchemaGetter.forbiddenEncoding,
        }),
    ),
);

const decodePrefixedEd25519 = (text: string): Effect.Effect<Ed25519Key, EncodingError.EncodingError | CryptoError.CryptoError> => {
    const isPrivate = text.startsWith(prefixes.private);
    return Base64.decode(stripPrefix(text, isPrivate ? prefixes.private : prefixes.public)).pipe(
        Effect.fromResult,
        Effect.flatMap((bytes): Effect.Effect<Ed25519Key, CryptoError.CryptoError> => (isPrivate ? Signature.privateKey(Signature.ed25519, bytes) : Signature.publicKey(Signature.ed25519, bytes))),
    );
};

const missingChallenger = (signatureHeader: string) => new Cause.IllegalArgumentError(`${signatureHeader}: key cannot derive endpoint verification challenge`);

const respondChallenge = function (this: Pick<Scheme<never, never, never, never>, 'signatureHeader' | 'challenge'>, keys: Array.NonEmptyReadonlyArray<Pick<LoadedKey<never>, 'challenge'>>, headers: Headers.Headers): Effect.Effect<Option.Option<Headers.Headers>, CryptoError.CryptoError> {
    const label = this.challenge;
    const responder = keys.find((key) => key.challenge !== undefined)?.challenge;
    return Option.all([Option.fromUndefinedOr(label), Option.fromUndefinedOr(responder), Headers.get(headers, 'webhook-challenge').pipe(Option.filter(String.isNonEmpty))]).pipe(
        Option.map(([challengeLabel, derive, value]) => Effect.map(derive(challengeLabel, value), (response) => Headers.fromInput({ 'webhook-challenge-response': response }))),
        Effect.transposeOption,
    );
};

const verifyChallengeWithKeys = function (
    this: Pick<Scheme<never, never, never, never>, 'signatureHeader' | 'challenge'>,
    keys: Array.NonEmptyReadonlyArray<Pick<LoadedKey<never>, 'challenge'>>,
    challenge: string,
    header: string,
): Effect.Effect<void, CryptoError.CryptoError | Cause.IllegalArgumentError | WebhookError> {
    const { challenge: label, signatureHeader } = this;
    return Effect.gen(function* () {
        const challengeLabel = yield* Effect.fromOption(Option.fromUndefinedOr(label), () => unsupportedChallenge(signatureHeader));
        yield* Boolean.match(String.isNonEmpty(header), {
            onTrue: () => Effect.void,
            onFalse: () => WebhookError.of({ _tag: 'Unsigned' }, 'webhook-challenge-response')(),
        });
        const challengers = yield* Array.match(keys.map(Struct.get('challenge')).filter(Predicate.isNotUndefined), {
            onEmpty: () => missingChallenger(signatureHeader),
            onNonEmpty: Effect.succeed,
        });
        const received = encoder.encode(header);
        const expected = yield* Effect.forEach(challengers, (derive) => derive(challengeLabel, challenge));
        yield* Boolean.match(
            expected.some((candidate) => Mac.timingSafeEqual(received, encoder.encode(candidate))),
            {
                onTrue: () => Effect.void,
                onFalse: () => WebhookError.of({ _tag: 'Mismatch' }, 'webhook-challenge-response')(),
            },
        );
    });
};

const makeChallenge = (mac: Mac.Mac['Service']) => (endpointKey: Uint8Array) =>
    Effect.fnUntraced(function* (label: string, challenge: string) {
        const rootKey = yield* Mac.key(Mac.hmacSha256, endpointKey);
        const derived = yield* mac.sign(rootKey, challengeDomain);
        const verificationKey = yield* Mac.key(Mac.hmacSha256, derived);
        const tag = yield* mac.sign(verificationKey, encoder.encode(challenge));
        return `${label},${Base64.encode(tag)}`;
    });

const readExtractable = (effect: Effect.Effect<Uint8Array, CryptoError.CryptoError>): Effect.Effect<Option.Option<Uint8Array>, CryptoError.CryptoError> => effect.pipe(Effect.asSome, Effect.catchReason('CryptoError', 'NotExtractable', Function.constant(Effect.succeedNone)));

const loadMacKey = Effect.fnUntraced(function* <EKey = never>(label: string, algorithm: Mac.Algorithm, input: Mac.Key | Effect.Effect<Mac.Key, EKey>) {
    const key = Effect.isEffect(input) ? yield* input : input;
    yield* Boolean.match(key.algorithm.name === algorithm.name, {
        onTrue: () => Effect.void,
        onFalse: () => new CryptoError.CryptoError({ module: 'Mac', method: 'key', reason: new CryptoError.InvalidKey({ description: `expected ${algorithm.name} key, received ${key.algorithm.name}` }) }),
    });
    const [mac, bytes] = yield* Effect.all([Mac.Mac, readExtractable(Mac.toBytes(key))]);
    return {
        label,
        canSign: true,
        sign: (content: Uint8Array) => mac.sign(key, content),
        verify: (signature: Uint8Array, content: Uint8Array) => mac.verify(key, signature, content),
        challenge: bytes.pipe(Option.map(makeChallenge(mac)), Option.getOrUndefined),
    };
});

const loadEd25519Key = Effect.fnUntraced(function* <EKey = never, RHash = never>(label: string, input: Ed25519Key | Effect.Effect<Ed25519Key, EKey>, resolveDigest: Effect.Effect<Option.Option<Digest.Digest['Service']>, never, RHash>, endpointId?: string) {
    const key = Effect.isEffect(input) ? yield* input : input;
    const [signer, digest, mac] = yield* Effect.all([Signature.Signature, resolveDigest, Effect.serviceOption(Mac.Mac)]);
    const hash = Option.match(digest, { onNone: () => Effect.succeed<Uint8Array>, onSome: (service) => (content: Uint8Array) => service.digest(Digest.sha256, content) });
    const isPrivate = Signature.isPrivateKey(key);
    const publicKey = isPrivate ? yield* signer.publicKeyOf(key) : key;
    const rawPublic = endpointId !== undefined && Option.isSome(mac) ? yield* readExtractable(Signature.toBytes(publicKey)) : Option.none<Uint8Array>();
    const challenge = Option.all([Option.fromUndefinedOr(endpointId), mac, rawPublic]).pipe(
        Option.map(([id, macService, publicBytes]) => makeChallenge(macService)(Bytes.concat([publicBytes, encoder.encode(`.${id}`)]))),
        Option.getOrUndefined,
    );
    return {
        label,
        canSign: isPrivate,
        sign: isPrivate ? (content: Uint8Array): Effect.Effect<Uint8Array, CryptoError.CryptoError | Cause.IllegalArgumentError> => Effect.flatMap(hash(content), (data) => signer.sign(key, data)) : () => new Cause.IllegalArgumentError('public key: verifies alone, sign with a shared secret or private key'),
        verify: (signature: Uint8Array, content: Uint8Array) => Effect.flatMap(hash(content), (data) => signer.verify(publicKey, signature, data)),
        challenge,
    };
});

const encodeSigningInput = (content: Scheme['content'], parts: readonly string[], body: Uint8Array): Uint8Array =>
    Option.fromUndefinedOr(content).pipe(
        Option.match({
            onNone: () => body,
            onSome: (spec) => {
                const segments = spec.prefix === undefined ? parts : [spec.prefix, ...parts];
                return Array.isReadonlyArrayNonEmpty(segments) ? Bytes.concat([encoder.encode(`${segments.join(spec.separator)}${spec.separator}`), body]) : body;
            },
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scheme };
