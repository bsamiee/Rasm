import { Array, Cause, type Context, Data, DateTime, Duration, Effect, Equivalence, Function, Match, Option, Order, Predicate, Record, Redacted, Schema, Struct } from 'effect';
import { CryptoError, Digest, KeyFormat, Mac, Signature } from 'effect/crypto';
import { Headers, type HttpClientError, HttpClientRequest, type HttpClientResponse, type HttpServerError, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { component, componentIdentity, createSignature, isSignatureError, type MessageDescriptor, type RequestDescriptor, type SignatureError, type SignatureErrorCode, type VerifiedSignature, verifySignature } from 'http-message-sig';
import { isValidKeyStr, parseDictionary, serializeDictionary } from 'structured-headers';
import { HttpSecurityError } from '#/errors';
import { bodyBytes } from '#/message/body-bytes';

// --- [VALUES] --------------------------------------------------------------------------

const encoder = new TextEncoder();
const signatureAlgorithms = { ed25519: Signature.ed25519, 'ecdsa-p256-sha256': Signature.ecdsaP256, 'ecdsa-p384-sha384': Signature.ecdsaP384, 'ml-dsa-44': Signature.mlDsa44, 'rsa-pss-sha512': Signature.rsaPssSha512, 'rsa-v1_5-sha256': Signature.rsaPkcs1v15Sha256 } as const;
const digestAlgorithms = { 'sha-256': Digest.sha256, 'sha-512': Digest.sha512 } as const;
const labelSuffix = /^(?:_[1-9]\d*)?$/v;
const pemLabel = /-----BEGIN (?<label>[^\n\r\-]+)-----/v;
const pemDecoders: Record.ReadonlyRecord<string, (spec: Signature.Algorithm, text: string) => Effect.Effect<Signature.PrivateKey | Signature.PublicKey, CryptoError.CryptoError>> = {
    'PUBLIC KEY': (spec, text) => KeyFormat.decodePublic(KeyFormat.pem(KeyFormat.spki), spec, text),
    'PRIVATE KEY': (spec, text) => KeyFormat.decodePrivate(KeyFormat.pem(KeyFormat.pkcs8), spec, text),
    'RSA PRIVATE KEY': (spec, text) => KeyFormat.decodePrivate(KeyFormat.pem(KeyFormat.pkcs1), spec, text),
    'EC PRIVATE KEY': (spec, text) => KeyFormat.decodePrivate(KeyFormat.pem(KeyFormat.sec1), spec, text),
};
const refusals = {
    MissingField: 'Unsigned',
    MalformedField: 'Unsigned',
    LabelRequired: 'Unsigned',
    LabelMismatch: 'Unsigned',
    DuplicateLabel: 'Unsigned',
    InvalidComponent: 'Unsigned',
    DuplicateComponent: 'Unsigned',
    UnsupportedFeature: 'Unsigned',
    PolicyViolation: 'Unsigned',
    AlgorithmMismatch: 'Mismatch',
    VerificationFailed: 'Mismatch',
    ResolverFailed: 'Mismatch',
} as const satisfies Record<SignatureErrorCode, 'Unsigned' | 'Mismatch'>;

// --- [TYPES] ---------------------------------------------------------------------------

type Material = Signature.PrivateKey | Signature.PublicKey | Mac.Key;
type KeyInput<Held> = Held | { readonly keyid?: string | undefined; readonly key: Held };
type Verifier = { readonly keyid?: string; readonly algorithm: MessageSignature['algorithm']; readonly verify: (signature: Uint8Array, data: Uint8Array) => Effect.Effect<boolean, CryptoError.CryptoError>; readonly digest: Digest.Digest['Service'] };
type Key = Data.TaggedEnum<{ Signing: Verifier & { readonly sign: (data: Uint8Array) => Effect.Effect<Uint8Array, CryptoError.CryptoError> }; Verifying: Verifier }>;
type KeyDecoder = { readonly name: string; readonly decodeText: (text: string) => Effect.Effect<Material, CryptoError.CryptoError>; readonly decodeJwk: (jwk: KeyFormat.JsonWebKey) => Effect.Effect<Material, CryptoError.CryptoError> };
type Services = Mac.Mac | Signature.Signature | Digest.Digest;
type SignOptions = { readonly nonce?: string; readonly request?: HttpServerRequest.HttpServerRequest };
const Key = Data.taggedEnum<Key>();

class MessageSignature extends Schema.Class<MessageSignature, { readonly brand: unique symbol }>('MessageSignature')({
    algorithm: Schema.Literals([...Record.keys(signatureAlgorithms), 'hmac-sha256']),
    label: Schema.String.check(Schema.makeFilter(isValidKeyStr, { expected: 'RFC 8941 dictionary key' })).pipe(Schema.optionalKey),
    components: Schema.Union([Schema.String, Schema.Struct({ name: Schema.String, parameters: Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Finite, Schema.Boolean])) })]).pipe(
        Schema.Array,
        Schema.withDecodingDefaultKey(Effect.succeed(['@method', '@target-uri'])),
        Schema.withConstructorDefault(Effect.succeed(['@method', '@target-uri'])),
    ),
    contentDigest: Schema.Literals([...Record.keys(digestAlgorithms), false]).pipe(Schema.withDecodingDefaultKey(Effect.succeed('sha-256' as const)), Schema.withConstructorDefault(Effect.succeed('sha-256' as const))),
    tag: Schema.String.pipe(Schema.optionalKey),
    expires: Schema.Duration.check(Schema.makeIsBetween({ order: Duration.Order })({ minimum: Duration.zero, maximum: Duration.infinity, exclusiveMaximum: true })).pipe(Schema.optionalKey),
}) {
    readonly #covered = Array.dedupeWith([...this.components, ...(this.contentDigest === false || this.components.map(componentIdentity).includes(componentIdentity(component('content-digest', { key: this.contentDigest }))) ? [] : ['content-digest'])], Equivalence.mapInput(Equivalence.String, componentIdentity));

    readonly #digest = this.contentDigest === false ? Option.none() : Option.some({ name: this.contentDigest, algorithm: digestAlgorithms[this.contentDigest] });

    loadKey(input: KeyInput<Signature.PrivateKey | Mac.Key>): Effect.Effect<Data.TaggedEnum.Value<Key, 'Signing'>, CryptoError.CryptoError, Services>;
    loadKey(input: KeyInput<Signature.PublicKey>): Effect.Effect<Data.TaggedEnum.Value<Key, 'Verifying'>, CryptoError.CryptoError, Services>;
    loadKey(input: KeyInput<Redacted.Redacted<string> | KeyFormat.JsonWebKey | Material>): Effect.Effect<Key, CryptoError.CryptoError, Services>;
    loadKey(input: KeyInput<Redacted.Redacted<string> | KeyFormat.JsonWebKey | Material>): Effect.Effect<Key, CryptoError.CryptoError, Services> {
        const { algorithm } = this;
        const { keyid, key } = Predicate.hasProperty(input, 'key') ? input : { keyid: undefined, key: input };
        const { name, decodeText, decodeJwk } = keyDecoders[algorithm];
        return Effect.gen(function* () {
            const [digest, mac, signer, material] = yield* Effect.all([
                Digest.Digest,
                Mac.Mac,
                Signature.Signature,
                Match.value(key).pipe(
                    Match.whenOr(Mac.isKey, Signature.isPrivateKey, Signature.isPublicKey, (held): Effect.Effect<Material, CryptoError.CryptoError> => (held.algorithm.name === name ? Effect.succeed(held) : invalidKey(name, held.algorithm.name))),
                    Match.when(Redacted.isRedacted, (secret) => decodeText(Redacted.value(secret))),
                    Match.orElse(decodeJwk),
                ),
            ]);
            const held = { algorithm, digest, ...(keyid !== undefined && { keyid }) };
            return yield* Match.value(material).pipe(
                Match.when(Mac.isKey, (secret) => Effect.succeed(Key.Signing({ ...held, sign: (data) => mac.sign(secret, data), verify: (signature, data) => mac.verify(secret, signature, data) }))),
                Match.when(Signature.isPrivateKey, (secret) => Effect.map(signer.publicKeyOf(secret), (shared) => Key.Signing({ ...held, sign: (data) => signer.sign(secret, data), verify: (signature, data) => signer.verify(shared, signature, data) }))),
                Match.orElse((shared) => Effect.succeed(Key.Verifying({ ...held, verify: (signature, data) => signer.verify(shared, signature, data) }))),
            );
        });
    }

    sign(keys: Array.NonEmptyReadonlyArray<Data.TaggedEnum.Value<Key, 'Signing'>>, message: HttpClientRequest.HttpClientRequest, options?: SignOptions): Effect.Effect<HttpClientRequest.HttpClientRequest, CryptoError.CryptoError | Cause.IllegalArgumentError>;
    sign(keys: Array.NonEmptyReadonlyArray<Data.TaggedEnum.Value<Key, 'Signing'>>, message: HttpServerResponse.HttpServerResponse, options?: SignOptions): Effect.Effect<HttpServerResponse.HttpServerResponse, CryptoError.CryptoError | Cause.IllegalArgumentError>;
    sign(
        keys: Array.NonEmptyReadonlyArray<Data.TaggedEnum.Value<Key, 'Signing'>>,
        message: HttpClientRequest.HttpClientRequest | HttpServerResponse.HttpServerResponse,
        options: SignOptions = {},
    ): Effect.Effect<HttpClientRequest.HttpClientRequest | HttpServerResponse.HttpServerResponse, CryptoError.CryptoError | Cause.IllegalArgumentError> {
        const { expires, label = 'sig1', tag } = this;
        return Effect.gen({ self: this }, function* () {
            const created = DateTime.toEpochSeconds(yield* DateTime.now);
            const digested = yield* this.#digest.pipe(
                Option.map(({ name, algorithm }) =>
                    bodyBytes(message.body).pipe(
                        Effect.flatMap((body) => keys[0].digest.digest(algorithm, body)),
                        Effect.map((bytes) => serializeDictionary({ [name]: new Uint8Array(bytes) })),
                    ),
                ),
                Effect.transposeOption,
            );
            const covered = Headers.fromInput({ 'content-digest': Option.getOrUndefined(digested) });
            const fields = fieldsOf(Headers.merge(message.headers, covered));
            const descriptor: MessageDescriptor = HttpClientRequest.isHttpClientRequest(message) ? { ...requestOf(message), fields } : { kind: 'response', status: message.status, fields, ...(options.request !== undefined && { request: requestOf(options.request) }) };
            const parameters = { created, ...(expires !== undefined && { expires: created + Math.floor(Duration.toSeconds(expires)) }) };
            const signed = yield* Effect.forEach(keys, (key, index) =>
                attempt((run) =>
                    createSignature(descriptor, {
                        label: keys.length === 1 ? label : `${label}_${index + 1}`,
                        components: this.#covered,
                        parameters: { ...parameters, alg: key.algorithm, ...Struct.pick(key, ['keyid']), ...(tag !== undefined && { tag }), ...Struct.pick(options, ['nonce']) },
                        signer: { algorithm: key.algorithm, sign: (data) => run(key.sign(data)) },
                    }),
                ),
            ).pipe(Effect.catchIf(isSignatureError, (error) => new Cause.IllegalArgumentError(error.message)));
            const added = Headers.merge(covered, Headers.fromInput({ signature: signed.map(Struct.get('signature')).join(', '), 'signature-input': signed.map(Struct.get('signatureInput')).join(', ') }));
            return HttpClientRequest.isHttpClientRequest(message) ? HttpClientRequest.setHeaders(message, added) : HttpServerResponse.setHeaders(message, added);
        });
    }

    verify(
        keys: Array.NonEmptyReadonlyArray<Key>,
        message: HttpServerRequest.HttpServerRequest | HttpClientResponse.HttpClientResponse,
        tolerance: Duration.Duration,
    ): Effect.Effect<Pick<VerifiedSignature, 'label' | 'components' | 'parameters'>, CryptoError.CryptoError | HttpSecurityError | HttpServerError.HttpServerError | HttpClientError.HttpClientError> {
        const { algorithm, tag } = this;
        return Effect.gen({ self: this }, function* () {
            const now = DateTime.toEpochSeconds(yield* DateTime.now);
            const descriptor: MessageDescriptor = HttpServerRequest.TypeId in message ? requestOf(message) : { kind: 'response', status: message.status, fields: fieldsOf(message.headers), request: requestOf(message.request) };
            const inputs = yield* dictionaryOf(message.headers, 'signature-input');
            const policy = { algorithms: [algorithm], requiredComponents: this.#covered, requiredParameters: ['created'], now, clockSkew: Number.MAX_SAFE_INTEGER };
            const verified = yield* Effect.forEach(
                Array.filter(inputs, ([label]) => this.label === undefined || (label.startsWith(this.label) && labelSuffix.test(label.slice(this.label.length)))),
                ([label, [, claims]]) =>
                    attempt((run) =>
                        verifySignature(descriptor, {
                            label,
                            policy,
                            resolveVerifier: ({ parameters: { keyid } }) => {
                                const named = keys.filter((key) => key.keyid === keyid);
                                const candidates = keyid === undefined ? keys : Array.match(named, { onEmpty: () => keys.filter((key) => key.keyid === undefined), onNonEmpty: Function.identity });
                                return {
                                    algorithm,
                                    verify: (data, signature) =>
                                        run(
                                            Effect.map(
                                                Effect.findFirst(candidates, (key) => key.verify(signature, data)),
                                                Option.isSome,
                                            ),
                                        ),
                                };
                            },
                        }),
                    ).pipe(
                        Effect.catchIf(isSignatureError, (error) => HttpSecurityError.of({ _tag: error.code === 'PolicyViolation' && (claims.get('alg') ?? algorithm) !== algorithm ? 'Mismatch' : refusals[error.code] }, 'signature', error)),
                        Effect.filterOrFail(
                            ({ parameters }) => tag === undefined || parameters.tag === tag,
                            () => HttpSecurityError.of({ _tag: 'Mismatch' }, 'signature'),
                        ),
                        Effect.tap(({ parameters: { created, expires } }) => HttpSecurityError.rejectStale('signature', tolerance, { issued: Option.map(Option.fromUndefinedOr(created), DateTime.fromEpochSeconds), expires: Option.map(Option.fromUndefinedOr(expires), DateTime.fromEpochSeconds) })),
                        Effect.flip,
                    ),
            ).pipe(Effect.flip, Effect.mapError(Array.match({ onEmpty: () => HttpSecurityError.of({ _tag: 'Unsigned' }, 'signature'), onNonEmpty: Array.max(closest) })));
            yield* this.#digest.pipe(
                Option.map(
                    Effect.fnUntraced(function* (covered) {
                        const expected = yield* Option.fromUndefinedOr((yield* dictionaryOf(message.headers, 'content-digest')).get(covered.name)).pipe(
                            Option.map(([value]) => value),
                            Option.filter((value) => value instanceof ArrayBuffer),
                            Effect.fromOption(() => HttpSecurityError.of({ _tag: 'Unsigned' }, 'content-digest')),
                        );
                        const body: Effect.Effect<ArrayBuffer, HttpServerError.HttpServerError | HttpClientError.HttpClientError> = message.arrayBuffer;
                        const actual = yield* keys[0].digest.digest(covered.algorithm, new Uint8Array(yield* body));
                        yield* Mac.timingSafeEqual(actual, new Uint8Array(expected)) ? Effect.void : HttpSecurityError.of({ _tag: 'Mismatch' }, 'content-digest');
                    }),
                ),
                Effect.transposeOption,
            );
            return Struct.pick(verified, ['label', 'components', 'parameters']);
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const closest = Order.mapInput(Order.Number, (miss: CryptoError.CryptoError | HttpSecurityError) => (CryptoError.isCryptoError(miss) ? 3 : HttpSecurityError.fields.reason.matchOrElse(miss.reason, { Mismatch: () => 1, Stale: () => 2 }, () => 0)));

// --- [KEYS]

const invalidKey = (expected: string, actual: string, cause?: unknown) => Effect.fail(new CryptoError.CryptoError({ module: 'MessageSignature', method: 'loadKey', reason: new CryptoError.InvalidKey({ description: `expected ${expected} key, received ${actual}`, cause }) }));

const keyDecoders: Record.ReadonlyRecord<MessageSignature['algorithm'], KeyDecoder> = {
    ...Record.map(signatureAlgorithms, (spec: Signature.Algorithm): KeyDecoder => ({
        name: spec.name,
        decodeText: (text) => {
            const label = pemLabel.exec(text)?.groups?.['label'] ?? 'text holding no PEM block';
            return Option.match(Record.get(pemDecoders, label), {
                onNone: () => invalidKey(`PEM ${Record.keys(pemDecoders).join(', ')}`, label),
                onSome: (decode) => decode(spec, text).pipe(Effect.catchDefect((defect) => (Predicate.hasProperty(defect, 'name') && defect.name === 'OperationError' ? invalidKey(spec.name, 'PEM key of another algorithm', defect) : Effect.die(defect)))),
            });
        },
        decodeJwk: (jwk) => (jwk.d === undefined ? KeyFormat.decodePublic(KeyFormat.jwk, spec, jwk) : KeyFormat.decodePrivate(KeyFormat.jwk, spec, jwk)),
    })),
    'hmac-sha256': { name: Mac.hmacSha256.name, decodeText: (text) => Mac.key(Mac.hmacSha256, encoder.encode(text)), decodeJwk: (jwk) => KeyFormat.decodeSecret(KeyFormat.jwk, Mac.hmacSha256, jwk) },
};

// --- [MESSAGES]

const fieldsOf = (headers: Headers.Headers) => Array.flatMap(Record.toEntries(headers), ([name, value]) => (Predicate.isString(value) ? [{ name, value }] : []));

const requestOf = (request: HttpClientRequest.HttpClientRequest | HttpServerRequest.HttpServerRequest): RequestDescriptor => {
    const [url, sent] = HttpClientRequest.isHttpClientRequest(request) ? [HttpClientRequest.toUrl(request), request.url] : [HttpServerRequest.toURL(request.modify({ url: request.originalUrl })), request.originalUrl];
    return { kind: 'request', method: request.method, targetUri: Option.match(url, { onNone: () => sent, onSome: Struct.get('href') }), fields: fieldsOf(request.headers) };
};

const dictionaryOf = (headers: Headers.Headers, name: string) => Effect.fromOption(Headers.get(headers, name), () => HttpSecurityError.of({ _tag: 'Unsigned' }, name)).pipe(Effect.flatMap((raw) => Effect.try({ try: () => parseDictionary(raw), catch: HttpSecurityError.from({ _tag: 'Unsigned' }, name) })));

const attempt = <A>(operation: (run: <B>(effect: Effect.Effect<B, CryptoError.CryptoError>) => Promise<B>) => Promise<A>): Effect.Effect<A, CryptoError.CryptoError | SignatureError> =>
    Effect.contextWith((context: Context.Context<never>) => Effect.tryPromise({ try: (signal) => operation((effect) => Effect.runPromiseWith(context)(effect, { signal })), catch: (thrown) => new Cause.UnknownError(thrown) })).pipe(
        Effect.catch(({ cause }) => (isSignatureError(cause) || CryptoError.isCryptoError(cause) ? Effect.fail(cause) : Effect.die(cause))),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { MessageSignature };
