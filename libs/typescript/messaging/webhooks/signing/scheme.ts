import { HttpSecurityError } from '@rasm/http/errors';
import { Array, Bytes, Cause, Data, DateTime, type Duration, Effect, Function, Match, Option, Predicate, Record, Redacted, Result, Schema, SchemaTransformation, String, Struct } from 'effect';
import { CryptoError, Digest, Mac, SecureRandom, Signature } from 'effect/crypto';
import { Base64, type EncodingError, Hex } from 'effect/encoding';
import { Headers, HttpClientRequest, HttpServerRequest } from 'effect/http';
import { Endpoint } from '#/endpoint';

// --- [TYPES] ---------------------------------------------------------------------------

type Ed25519Key = Signature.PrivateKey<Signature.Ed25519> | Signature.PublicKey<Signature.Ed25519>;
interface ByteEncoding {
    readonly encode: (bytes: Uint8Array) => string;
    readonly decode: (text: string) => Result.Result<Uint8Array, EncodingError.EncodingError>;
}
type Verifier = {
    readonly label: string;
    readonly verify: (signature: Uint8Array, content: Uint8Array) => Effect.Effect<boolean, CryptoError.CryptoError>;
    readonly challenge: ((label: string, value: string) => Effect.Effect<string, CryptoError.CryptoError>) | undefined;
};
type Key = Data.TaggedEnum<{
    Signing: Verifier & { readonly sign: (content: Uint8Array) => Effect.Effect<Uint8Array, CryptoError.CryptoError> };
    Verifying: Verifier;
}>;
const Key = Data.taggedEnum<Key>();

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8');
const prefixes = { secret: 'whsec_', private: 'whsk_', public: 'whpk_' } as const;
const utf8Encoding: ByteEncoding = { encode: (bytes) => decoder.decode(bytes), decode: (text) => Result.succeed(encoder.encode(text)) };

// --- [MODELS] --------------------------------------------------------------------------

class SymmetricKey extends Data.Class<{ readonly algorithm: Mac.Algorithm; readonly label: string }> {
    load(input: Redacted.Redacted<string> | Mac.Key) {
        return loadMacKey(this.label, this.algorithm, Mac.isKey(input) ? input : Mac.key(this.algorithm, encoder.encode(Redacted.value(input))));
    }
}

const tokenKey = {
    load: (input: Redacted.Redacted<string>): Effect.Effect<Data.TaggedEnum.Value<Key, 'Signing'>, CryptoError.CryptoError> =>
        Result.liftPredicate(
            encoder.encode(Redacted.value(input)),
            (bytes) => bytes.length > 0,
            () => new CryptoError.CryptoError({ module: 'Mac', method: 'key', reason: new CryptoError.InvalidKey({ description: 'token secret must be non-empty' }) }),
        ).pipe(
            Result.map((bytes) => Key.Signing({ label: '', sign: Function.constant(Effect.succeed(bytes)), verify: (signature) => Effect.succeed(Mac.timingSafeEqual(signature, bytes)), challenge: undefined })),
            Effect.fromResult,
        ),
};

const standardKey = {
    load: (input: Redacted.Redacted<string> | Mac.Key | Ed25519Key): Effect.Effect<Key, EncodingError.EncodingError | CryptoError.CryptoError, Mac.Mac | Signature.Signature> =>
        Match.value(input).pipe(
            Match.when(Mac.isKey, (macKey) => loadMacKey('v1', Mac.hmacSha256, macKey)),
            Match.when(Redacted.isRedacted, (secret) => secret.pipe(Redacted.value, decodeStandardKey, Effect.flatMap(standardKey.load))),
            Match.orElse((ed25519Key) => loadEd25519Key({ label: 'v1a', input: ed25519Key })),
        ),
};

class Scheme<out ESecret = EncodingError.EncodingError, out R = Mac.Mac | Signature.Signature, in K = Redacted.Redacted<string> | Mac.Key | Ed25519Key, out L extends Key = Key> extends Data.Class<{
    readonly signatureHeader: string;
    readonly format: Data.TaggedEnum<{ Value: { readonly prefix?: string | undefined }; Entries: { readonly separator: string; readonly valueSeparator: string } }>;
    readonly id?: Data.TaggedEnum<{ Signed: { readonly header: string }; Unsigned: { readonly header: string } }> | undefined;
    readonly timestamp?: Data.TaggedEnum<{ Header: { readonly name: string }; Entry: { readonly name: string } }> | undefined;
    readonly content?: { readonly separator: string; readonly prefix?: string } | undefined;
    readonly encoding: ByteEncoding;
    readonly challenge?: string | undefined;
    readonly query?: string | undefined;
    readonly loader: {
        readonly load: (input: K) => Effect.Effect<L, ESecret | CryptoError.CryptoError, R>;
    };
}> {
    // --- [CONSTRUCTORS]

    static readonly Format = Data.taggedEnum<Scheme['format']>();
    static readonly Id = Data.taggedEnum<NonNullable<Scheme['id']>>();
    static readonly Timestamp = Data.taggedEnum<NonNullable<Scheme['timestamp']>>();

    static readonly #grammarOf = Scheme.Format.$match({
        Value: ({ prefix }) => ({
            read: (header: string) => (prefix === undefined || String.toLowerCase(header).startsWith(String.toLowerCase(prefix)) ? [{ label: '', value: header.slice(prefix?.length ?? 0) }] : []),
            write: (entries: readonly { readonly label: string; readonly value: string }[]) => `${prefix ?? ''}${entries[0]?.value ?? ''}`,
        }),
        Entries: ({ separator, valueSeparator }) => ({
            read: (header: string) =>
                Array.filterMap(header.split(separator), (part) => {
                    const split = part.indexOf(valueSeparator);
                    return split === -1 ? Result.failVoid : Result.succeed({ label: String.trim(part.slice(0, split)), value: String.trim(part.slice(split + valueSeparator.length)) });
                }),
            write: (entries: readonly { readonly label: string; readonly value: string }[]) => entries.map(({ label, value }) => `${label}${valueSeparator}${value}`).join(separator),
        }),
    });

    static readonly prefixed = (prefix: string) =>
        new Scheme({
            signatureHeader: `${prefix}-signature`,
            format: Scheme.Format.Entries({ separator: ' ', valueSeparator: ',' }),
            id: Scheme.Id.Signed({ header: `${prefix}-id` }),
            timestamp: Scheme.Timestamp.Header({ name: `${prefix}-timestamp` }),
            content: { separator: '.' },
            encoding: Base64,
            challenge: 'v1',
            loader: standardKey,
        });

    static readonly standardAsymmetric = (endpointId: string) =>
        Result.liftPredicate(
            endpointId,
            (id) => String.isNonEmpty(id) && !id.includes('.'),
            () => new Cause.IllegalArgumentError('endpointId must be non-empty and must not contain "."'),
        ).pipe(
            Result.map((id) => new Scheme({ ...Scheme.standard, content: { separator: '.', prefix: id }, challenge: 'v2a', loader: new PrehashedEd25519Key({ endpointId: id }) })),
            Result.getOrThrow,
        );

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
        new Scheme<never, Mac.Mac, Redacted.Redacted<string> | Mac.Key, Data.TaggedEnum.Value<Key, 'Signing'>>({
            signatureHeader,
            format: Scheme.Format.Entries({ separator: options.separator ?? ',', valueSeparator: '=' }),
            id: options.idHeader === undefined ? undefined : Scheme.Id.Unsigned({ header: options.idHeader }),
            timestamp: options.timestamp === undefined ? undefined : Scheme.Timestamp.Entry({ name: options.timestamp }),
            content: options.timestamp === undefined ? undefined : { separator: options.contentSeparator ?? '.' },
            encoding: Hex,
            loader: new SymmetricKey({ algorithm: options.algorithm ?? Mac.hmacSha256, label }),
        });

    static readonly raw = (signatureHeader: string, options: { readonly algorithm?: Mac.Algorithm | undefined; readonly encoding?: ByteEncoding | undefined; readonly idHeader?: string | undefined } = {}) =>
        new Scheme<never, Mac.Mac, Redacted.Redacted<string> | Mac.Key, Data.TaggedEnum.Value<Key, 'Signing'>>({
            signatureHeader,
            format: Scheme.Format.Value({}),
            id: options.idHeader === undefined ? undefined : Scheme.Id.Unsigned({ header: options.idHeader }),
            encoding: options.encoding ?? Hex,
            loader: new SymmetricKey({ algorithm: options.algorithm ?? Mac.hmacSha256, label: '' }),
        });

    static readonly token = (signatureHeader: string, options: { readonly prefix?: string | undefined; readonly idHeader?: string | undefined; readonly queryParam?: string | undefined } = {}) =>
        new Scheme<never, never, Redacted.Redacted<string>, Data.TaggedEnum.Value<Key, 'Signing'>>({
            signatureHeader,
            format: Scheme.Format.Value({ prefix: options.prefix }),
            id: options.idHeader === undefined ? undefined : Scheme.Id.Unsigned({ header: options.idHeader }),
            encoding: utf8Encoding,
            query: options.queryParam,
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
    static readonly slack = new Scheme<never, Mac.Mac, Redacted.Redacted<string> | Mac.Key, Data.TaggedEnum.Value<Key, 'Signing'>>({
        ...Scheme.keyed('x-slack-signature', 'v0'),
        timestamp: Scheme.Timestamp.Header({ name: 'x-slack-request-timestamp' }),
        content: { separator: ':', prefix: 'v0' },
    });
    static readonly discord = new Scheme({
        ...Scheme.raw('x-signature-ed25519'),
        timestamp: Scheme.Timestamp.Header({ name: 'x-signature-timestamp' }),
        content: { separator: '' },
        loader: {
            load: (input: Redacted.Redacted<string> | Ed25519Key) =>
                loadEd25519Key({
                    label: '',
                    input: Redacted.isRedacted(input)
                        ? input.pipe(
                              Redacted.value,
                              Hex.decode,
                              Effect.fromResult,
                              Effect.flatMap((bytes) => Signature.publicKey(Signature.ed25519, bytes)),
                          )
                        : input,
                }),
        },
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

    static readonly EpochSeconds = Schema.Natural.pipe(Schema.decodeTo(Schema.DateTimeUtcFromMillis, SchemaTransformation.transform({ decode: (seconds) => seconds * 1000, encode: (millis) => Math.floor(millis / 1000) })));

    readonly #grammar = Scheme.#grammarOf(this.format);
    readonly #signedId = Option.fromUndefinedOr(this.id).pipe(Option.filter(Scheme.Id.$is('Signed')));
    readonly #entryStamp = Option.fromUndefinedOr(this.timestamp).pipe(Option.filter(Scheme.Timestamp.$is('Entry')), Option.map(Struct.get('name')));

    signingInput(id: string, timestamp: DateTime.Utc, body: Uint8Array) {
        return encodeSigningInput(this.content, [...this.#signedId.pipe(Option.as(id), Option.toArray), ...(this.timestamp === undefined ? [] : [`${DateTime.toEpochSeconds(timestamp)}`])], body);
    }

    parse(headers: Headers.Headers, body: Uint8Array, url?: URL) {
        return Option.match(Headers.get(headers, this.signatureHeader), {
            onNone: () =>
                Option.fromUndefinedOr(this.query).pipe(
                    Option.flatMapNullishOr((name) => url?.searchParams.get(name)),
                    Option.filter(String.isNonEmpty),
                    Result.fromOption(() => HttpSecurityError.of({ _tag: 'Unsigned' }, this.signatureHeader)),
                    Result.map((token) => ({ id: Option.none<string>(), timestamp: Option.none<DateTime.Utc>(), content: body, signatures: [{ label: '', bytes: encoder.encode(token) }], queryAuth: true })),
                ),
            onSome: (signed) =>
                Result.gen(this, function* () {
                    const entries = this.#grammar.read(signed);
                    const id = yield* Result.transposeMapOption(this.#signedId, ({ header }) =>
                        Headers.get(headers, header).pipe(
                            Option.filter(String.isNonEmpty),
                            Result.fromOption(() => HttpSecurityError.of({ _tag: 'Unsigned' }, header)),
                        ),
                    );
                    const stamp = yield* Result.transposeMapOption(Option.fromUndefinedOr(this.timestamp), (field) => {
                        const { subject, value } = Scheme.Timestamp.$match(field, {
                            Header: ({ name }) => ({ subject: name, value: Headers.get(headers, name) }),
                            Entry: ({ name }) => ({ subject: this.signatureHeader, value: Option.fromUndefinedOr(entries.findLast(({ label }) => label === name)?.value) }),
                        });
                        return value.pipe(
                            Result.fromOption(() => HttpSecurityError.of({ _tag: 'Unsigned' }, subject)),
                            Result.flatMap((raw) => Result.mapBoth(decodeEpochSeconds(raw), { onSuccess: (at) => ({ raw, at }), onFailure: () => HttpSecurityError.of({ _tag: 'Unsigned' }, subject) })),
                        );
                    });
                    const signatures = Array.filterMap(entries, ({ label, value }) => (Option.contains(this.#entryStamp, label) || !String.isNonEmpty(value) ? Result.failVoid : Result.mapBoth(this.encoding.decode(value), { onSuccess: (bytes) => ({ label, bytes }), onFailure: Function.constVoid })));
                    return { id, timestamp: Option.map(stamp, Struct.get('at')), content: encodeSigningInput(this.content, [...Option.toArray(id), ...stamp.pipe(Option.map(Struct.get('raw')), Option.toArray)], body), signatures, queryAuth: false };
                }),
        });
    }

    formatHeaders(id: string, timestamp: DateTime.Utc, signatures: readonly { readonly label: string; readonly bytes: Uint8Array }[]) {
        const seconds = `${DateTime.toEpochSeconds(timestamp)}`;
        return Headers.fromInput({
            ...(this.id === undefined ? {} : { [this.id.header]: id }),
            ...(this.timestamp === undefined ? {} : Scheme.Timestamp.$match(this.timestamp, { Header: ({ name }) => ({ [name]: seconds }), Entry: () => ({}) })),
            [this.signatureHeader]: this.#grammar.write([
                ...this.#entryStamp.pipe(
                    Option.map((label) => ({ label, value: seconds })),
                    Option.toArray,
                ),
                ...signatures.map(({ label, bytes }) => ({ label, value: this.encoding.encode(bytes) })),
            ]),
        });
    }

    // --- [PROTOCOL]

    static readonly bodyOf = (request: HttpClientRequest.HttpClientRequest) =>
        Match.value(request.body).pipe(
            Match.tag('Uint8Array', ({ body }) => Effect.succeed(body)),
            Match.tag('Empty', () => Effect.succeed(new Uint8Array())),
            Match.orElse(({ _tag }) => Effect.fail(new Cause.IllegalArgumentError(`body: ${_tag} body holds no bytes to sign`))),
        );

    sign(keys: Array.NonEmptyReadonlyArray<Data.TaggedEnum.Value<Key, 'Signing'>>, request: HttpClientRequest.HttpClientRequest, { nonce }: { readonly nonce: string }) {
        return Effect.gen({ self: this }, function* () {
            const [now, body] = yield* Effect.all([DateTime.now, Scheme.bodyOf(request)]);
            const content = this.signingInput(nonce, now, body);
            const signatures = yield* Effect.forEach(keys, ({ label, sign }) => Effect.map(sign(content), (bytes) => ({ label, bytes })));
            return HttpClientRequest.setHeaders(request, this.formatHeaders(nonce, now, signatures));
        });
    }

    verify(keys: Array.NonEmptyReadonlyArray<Key>, request: HttpServerRequest.HttpServerRequest, tolerance: Duration.Duration) {
        return Effect.gen({ self: this }, function* () {
            const body = yield* request.arrayBuffer;
            const parsed = yield* Effect.fromResult(this.parse(request.headers, new Uint8Array(body), Option.getOrUndefined(HttpServerRequest.toURL(request))));
            const candidates = Array.cartesian(keys, parsed.signatures).filter(([key, { label }]) => label === key.label);
            yield* Effect.findFirst(candidates, ([key, { bytes }]) => key.verify(bytes, parsed.content)).pipe(Effect.flatMap(Effect.fromOption(() => HttpSecurityError.of({ _tag: 'Mismatch' }, this.signatureHeader))));
            yield* parsed.timestamp.pipe(Endpoint.rejectStale(tolerance, this.signatureHeader));
            return { parameters: { nonce: Option.getOrUndefined(parsed.id) }, queryAuth: parsed.queryAuth };
        });
    }

    // --- [CHALLENGE]

    challengeResponse(keys: Array.NonEmptyReadonlyArray<Key>, headers: Headers.Headers): Effect.Effect<Option.Option<Headers.Headers>, CryptoError.CryptoError> {
        return Option.all([Option.fromUndefinedOr(this.challenge), Option.fromUndefinedOr(keys.find((key) => key.challenge !== undefined)?.challenge), Headers.get(headers, 'webhook-challenge').pipe(Option.filter(String.isNonEmpty))]).pipe(
            Option.map(([label, derive, value]) => Effect.map(derive(label, value), (response) => Headers.fromInput({ 'webhook-challenge-response': response }))),
            Effect.transposeOption,
        );
    }

    verifyChallengeKeys(keys: Array.NonEmptyReadonlyArray<Key>, challenge: string): Effect.Effect<(response: Headers.Headers) => Effect.Effect<void, HttpSecurityError>, CryptoError.CryptoError | Cause.IllegalArgumentError> {
        return Effect.gen({ self: this }, function* () {
            const label = yield* Effect.fromOption(Option.fromUndefinedOr(this.challenge), () => unsupportedChallenge(this.signatureHeader));
            const challengers = yield* Array.match(keys.map(Struct.get('challenge')).filter(Predicate.isNotUndefined), {
                onEmpty: () => missingChallenger(this.signatureHeader),
                onNonEmpty: Effect.succeed,
            });
            const expected = yield* Effect.forEach(challengers, (derive) => derive(label, challenge));
            return (response: Headers.Headers) =>
                Headers.get(response, 'webhook-challenge-response').pipe(
                    Option.filter(String.isNonEmpty),
                    Effect.fromOption(() => HttpSecurityError.of({ _tag: 'Unsigned' }, 'webhook-challenge-response')),
                    Effect.filterOrFail(
                        (header) => expected.some((candidate) => Mac.timingSafeEqual(encoder.encode(header), encoder.encode(candidate))),
                        () => HttpSecurityError.of({ _tag: 'Mismatch' }, 'webhook-challenge-response'),
                    ),
                    Effect.asVoid,
                );
        });
    }

    signChallenge(secret: K, challenge: string): Effect.Effect<string, ESecret | CryptoError.CryptoError | Cause.IllegalArgumentError, R | Mac.Mac> {
        const label = this.challenge;
        return label === undefined
            ? unsupportedChallenge(this.signatureHeader)
            : Effect.flatMap(this.loadKey(secret), (loaded): Effect.Effect<string, CryptoError.CryptoError | Cause.IllegalArgumentError> => (loaded.challenge === undefined ? missingChallenger(this.signatureHeader) : loaded.challenge(label, challenge)));
    }

    verifyChallenge(secrets: Array.NonEmptyReadonlyArray<K>, challenge: string, response: Headers.Headers): Effect.Effect<void, ESecret | CryptoError.CryptoError | Cause.IllegalArgumentError | HttpSecurityError, R | Mac.Mac> {
        return Effect.forEach(secrets, (secret) => this.loadKey(secret)).pipe(
            Effect.flatMap((keys) => this.verifyChallengeKeys(keys, challenge)),
            Effect.flatMap((check) => check(response)),
        );
    }
}

class PrehashedEd25519Key extends Data.Class<{ readonly endpointId: string }> {
    load(input: Redacted.Redacted<string> | Ed25519Key) {
        return loadEd25519Key({
            label: 'v2a',
            input: Redacted.isRedacted(input)
                ? input.pipe(
                      Redacted.value,
                      decodeStandardKey,
                      Effect.filterOrFail(
                          (key): key is Ed25519Key => !Mac.isKey(key),
                          () => new CryptoError.CryptoError({ module: 'Signature', method: 'key', reason: new CryptoError.InvalidKey({ description: `expected a ${prefixes.private} private or ${prefixes.public} public Ed25519 key` }) }),
                      ),
                  )
                : input,
            resolveDigest: Effect.asSome(Digest.Digest),
            endpointId: this.endpointId,
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const unsupportedChallenge = (signatureHeader: string) => new Cause.IllegalArgumentError(`${signatureHeader}: scheme does not define an endpoint verification challenge`);

const decodeEpochSeconds = Schema.decodeResult(Schema.String.check(Schema.isPattern(/^\d+$/u)).pipe(Schema.decodeTo(Schema.FiniteFromString), Schema.decodeTo(Scheme.EpochSeconds)));

const decodeStandardKey = (text: string) => {
    const [kind, prefix] = Option.getOrElse(
        Record.findFirst(prefixes, (candidate) => text.startsWith(candidate)),
        () => ['secret', ''] as const,
    );
    return Base64.decode(text.slice(prefix.length)).pipe(
        Effect.fromResult,
        Effect.flatMap((bytes): Effect.Effect<Mac.Key | Ed25519Key, CryptoError.CryptoError> => ({ secret: () => Mac.key(Mac.hmacSha256, bytes), private: () => Signature.privateKey(Signature.ed25519, bytes), public: () => Signature.publicKey(Signature.ed25519, bytes) })[kind]()),
    );
};

const missingChallenger = (signatureHeader: string) => new Cause.IllegalArgumentError(`${signatureHeader}: key cannot derive endpoint verification challenge`);

const makeChallenge = (mac: Mac.Mac['Service']) => (endpointKey: Uint8Array) =>
    Effect.fnUntraced(function* (label: string, challenge: string) {
        const rootKey = yield* Mac.key(Mac.hmacSha256, endpointKey);
        const derived = yield* mac.sign(rootKey, encoder.encode('wev-v1'));
        const verificationKey = yield* Mac.key(Mac.hmacSha256, derived);
        const tag = yield* mac.sign(verificationKey, encoder.encode(challenge));
        return `${label},${Base64.encode(tag)}`;
    });

const readExtractable = (effect: Effect.Effect<Uint8Array, CryptoError.CryptoError>): Effect.Effect<Option.Option<Uint8Array>, CryptoError.CryptoError> => effect.pipe(Effect.asSome, Effect.catchReason('CryptoError', 'NotExtractable', Function.constant(Effect.succeedNone)));

const loadMacKey = Effect.fnUntraced(function* <EKey = never>(label: string, algorithm: Mac.Algorithm, input: Mac.Key | Effect.Effect<Mac.Key, EKey>) {
    const key = Effect.isEffect(input) ? yield* input : input;
    yield* Effect.when(new CryptoError.CryptoError({ module: 'Mac', method: 'key', reason: new CryptoError.InvalidKey({ description: `expected ${algorithm.name} key, received ${key.algorithm.name}` }) }), Effect.succeed(key.algorithm.name !== algorithm.name));
    const [mac, bytes] = yield* Effect.all([Mac.Mac, readExtractable(Mac.toBytes(key))]);
    return Key.Signing({
        label,
        sign: (content) => mac.sign(key, content),
        verify: (signature, content) => mac.verify(key, signature, content),
        challenge: bytes.pipe(Option.map(makeChallenge(mac)), Option.getOrUndefined),
    });
});

const loadEd25519Key = Effect.fnUntraced(function* <EKey = never, RHash = never>({
    label,
    input,
    resolveDigest = Effect.succeedNone,
    endpointId,
}: {
    readonly label: string;
    readonly input: Ed25519Key | Effect.Effect<Ed25519Key, EKey>;
    readonly resolveDigest?: Effect.Effect<Option.Option<Digest.Digest['Service']>, never, RHash> | undefined;
    readonly endpointId?: string | undefined;
}) {
    const key = Effect.isEffect(input) ? yield* input : input;
    const [signer, digest, mac] = yield* Effect.all([Signature.Signature, resolveDigest, Effect.serviceOption(Mac.Mac)]);
    const hash = Option.match(digest, { onNone: () => Effect.succeed<Uint8Array>, onSome: (service) => (content: Uint8Array) => service.digest(Digest.sha256, content) });
    const publicKey = Signature.isPrivateKey(key) ? yield* signer.publicKeyOf(key) : key;
    const rawPublic = endpointId !== undefined && Option.isSome(mac) ? yield* readExtractable(Signature.toBytes(publicKey)) : Option.none<Uint8Array>();
    const verifier = {
        label,
        verify: (signature: Uint8Array, content: Uint8Array) => Effect.flatMap(hash(content), (data) => signer.verify(publicKey, signature, data)),
        challenge: Option.all([Option.fromUndefinedOr(endpointId), mac, rawPublic]).pipe(
            Option.map(([id, macService, publicBytes]) => makeChallenge(macService)(Bytes.concat([publicBytes, encoder.encode(`.${id}`)]))),
            Option.getOrUndefined,
        ),
    };
    return Signature.isPrivateKey(key) ? Key.Signing({ ...verifier, sign: (content) => Effect.flatMap(hash(content), (data) => signer.sign(key, data)) }) : Key.Verifying(verifier);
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
