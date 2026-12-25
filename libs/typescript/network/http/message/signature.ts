import { Array, Cause, type Context, DateTime, Duration, Effect, Equivalence, Function, Layer, Match, Option, Order, Predicate, Record, Redacted, Result, Schema, Struct } from 'effect';
import { CryptoError, Digest, KeyFormat, Mac, Signature } from 'effect/crypto';
import { Base64, Hex } from 'effect/encoding';
import { Headers, type HttpBody, HttpClient, HttpClientError, HttpClientRequest, type HttpClientResponse, HttpRouter, type HttpServerError, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { component, componentIdentity, createSignature, isSignatureError, type MessageDescriptor, type RequestDescriptor, type SignatureError, type SignatureErrorCode, verifySignature } from 'http-message-sig';
import { isValidKeyStr, parseDictionary, serializeDictionary } from 'structured-headers';
import { defaultField } from '#/default-field';
import { HttpError } from '#/errors';
import { isLifetime } from '#/lifetime';
import { bodyBytes } from '#/message/body-bytes';

// --- [VALUES] --------------------------------------------------------------------------

const encoder = new TextEncoder();
const signatureAlgorithms = { ed25519: Signature.ed25519, 'ecdsa-p256-sha256': Signature.ecdsaP256, 'ecdsa-p384-sha384': Signature.ecdsaP384, 'ml-dsa-44': Signature.mlDsa44, 'rsa-pss-sha512': Signature.rsaPssSha512, 'rsa-v1_5-sha256': Signature.rsaPkcs1v15Sha256 } as const;
const digestAlgorithms = { 'sha-256': Digest.sha256, 'sha-512': Digest.sha512 } as const;
const labelSuffix = /^(?:_[1-9]\d*)?$/v;
const pemBlock = /-----BEGIN (?<label>[^\n\r\-]+)-----(?<der>[^\-]*)/v;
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
type SigningKey = KeyInput<Redacted.Redacted<string> | KeyFormat.JsonWebKey | Signature.PrivateKey | Mac.Key>;
type VerifyingKey = SigningKey | KeyInput<Signature.PublicKey>;
type LoadedKey = { readonly keyid?: string; readonly sign?: (data: Uint8Array) => Effect.Effect<Uint8Array, CryptoError.CryptoError>; readonly verify: (signature: Uint8Array, data: Uint8Array) => Effect.Effect<boolean, CryptoError.CryptoError> };
type KeyDecoder = { readonly name: string; readonly decodeText: (text: string) => Effect.Effect<Material, CryptoError.CryptoError>; readonly decodeJwk: (jwk: KeyFormat.JsonWebKey) => Effect.Effect<Material, CryptoError.CryptoError> };
type Services = Mac.Mac | Signature.Signature | Digest.Digest;
interface Tolerance {
    readonly tolerance?: Duration.Input | undefined;
}

class MessageSignature extends Schema.Class<MessageSignature, { readonly brand: unique symbol }>('MessageSignature')({
    algorithm: Schema.Literals([...Record.keys(signatureAlgorithms), 'hmac-sha256']),
    label: Schema.String.check(Schema.makeFilter(isValidKeyStr, { expected: 'RFC 8941 dictionary key' })).pipe(Schema.optionalKey),
    components: defaultField(Schema.Array(Schema.Union([Schema.String, Schema.Struct({ name: Schema.String, parameters: Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Finite, Schema.Boolean])) })])), ['@method', '@target-uri']),
    contentDigest: defaultField(Schema.Literals([...Record.keys(digestAlgorithms), false]), 'sha-256'),
    tag: Schema.String.pipe(Schema.optionalKey),
    expires: Schema.DurationFromString.check(isLifetime).pipe(Schema.optionalKey),
}) {
    static readonly layerClient = ({ keys, ...policy }: ConstructorParameters<typeof MessageSignature>[0] & { readonly keys: Array.NonEmptyReadonlyArray<SigningKey> }): Layer.Layer<HttpClient.HttpClient, CryptoError.CryptoError, HttpClient.HttpClient | Services> =>
        Effect.all([HttpClient.HttpClient, MessageSignature.make(policy).loadSigner(keys)]).pipe(
            Effect.map(([http, { sign }]) => HttpClient.mapRequestEffect(http, (request) => Effect.mapError(sign(request), (cause) => new HttpClientError.HttpClientError({ reason: new HttpClientError.EncodeError({ request, cause, description: cause.message }) })))),
            Layer.effect(HttpClient.HttpClient),
        );

    static readonly layerRouter = ({
        keys,
        tolerance,
        ...policy
    }: ConstructorParameters<typeof MessageSignature>[0] & Tolerance & { readonly keys: Array.NonEmptyReadonlyArray<VerifyingKey> }): Layer.Layer<
        never,
        CryptoError.CryptoError,
        HttpRouter.HttpRouter | Services | HttpRouter.Request<'GlobalError', CryptoError.CryptoError | HttpError | HttpServerError.HttpServerError>
    > =>
        HttpRouter.middleware(
            Effect.map(
                MessageSignature.make(policy).loadVerifier(keys),
                ({ verify }) =>
                    (app) =>
                        HttpServerRequest.HttpServerRequest.use((request) => verify(request, { tolerance })).pipe(Effect.andThen(app)),
            ),
            { global: true },
        );

    readonly #covered = Array.dedupeWith([...this.components, ...(this.contentDigest === false || this.components.map(componentIdentity).includes(componentIdentity(component('content-digest', { key: this.contentDigest }))) ? [] : ['content-digest'])], Equivalence.mapInput(Equivalence.String, componentIdentity));

    readonly #digest = this.contentDigest === false ? Option.none() : Option.some({ name: this.contentDigest, algorithm: digestAlgorithms[this.contentDigest] });

    loadSigner(keys: Array.NonEmptyReadonlyArray<SigningKey>) {
        const { algorithm, expires, label = 'sig1', tag } = this;
        return Effect.gen({ self: this }, function* () {
            const { digest } = yield* Digest.Digest;
            const signers = yield* Effect.forEach(keys, (input) => Effect.flatMap(this.#load(input), ({ sign, ...key }) => (sign === undefined ? invalidKey('private or shared', 'public key') : Effect.succeed({ ...key, sign }))));
            const signatureHeaders = Effect.fnUntraced({ self: this }, function* ({ headers, body }: { readonly headers: Headers.Headers; readonly body: HttpBody.HttpBody }, describe: (fields: ReturnType<typeof fieldsOf>) => MessageDescriptor, nonce: string | undefined) {
                const created = DateTime.toEpochSeconds(yield* DateTime.now);
                const digested = yield* this.#digest.pipe(
                    Option.map(({ name, algorithm: hash }) =>
                        bodyBytes(body).pipe(
                            Effect.flatMap((bytes) => digest(hash, bytes)),
                            Effect.map((bytes) => serializeDictionary({ [name]: new Uint8Array(bytes) })),
                        ),
                    ),
                    Effect.transposeOption,
                );
                const covered = Headers.fromInput({ 'content-digest': Option.getOrUndefined(digested) });
                const descriptor = describe(fieldsOf(Headers.merge(headers, covered)));
                const parameters = { created, ...(expires !== undefined && { expires: created + Math.floor(Duration.toSeconds(expires)) }), alg: algorithm };
                const signed = yield* Effect.forEach(signers, ({ sign, ...identity }, index) =>
                    attempt((run) =>
                        createSignature(descriptor, {
                            label: signers.length === 1 ? label : `${label}_${index + 1}`,
                            components: this.#covered,
                            parameters: { ...parameters, ...Struct.pick(identity, ['keyid']), ...(tag !== undefined && { tag }), ...(nonce !== undefined && { nonce }) },
                            signer: { algorithm, sign: (data) => run(sign(data)) },
                        }),
                    ),
                ).pipe(Effect.catchIf(isSignatureError, (error) => new Cause.IllegalArgumentError(error.message)));
                return Headers.merge(covered, Headers.fromInput({ signature: signed.map(Struct.get('signature')).join(', '), 'signature-input': signed.map(Struct.get('signatureInput')).join(', ') }));
            });
            return {
                sign: (request: HttpClientRequest.HttpClientRequest, { nonce }: { readonly nonce?: string | undefined } = {}) =>
                    Effect.map(
                        signatureHeaders(request, (fields) => ({ ...requestOf(request), fields }), nonce),
                        (added) => HttpClientRequest.setHeaders(request, added),
                    ),
                signResponse: (response: HttpServerResponse.HttpServerResponse, { nonce, request }: { readonly nonce?: string | undefined; readonly request?: HttpServerRequest.HttpServerRequest | undefined } = {}) =>
                    Effect.map(
                        signatureHeaders(response, (fields) => ({ kind: 'response', status: response.status, fields, ...(request !== undefined && { request: requestOf(request) }) }), nonce),
                        (added) => HttpServerResponse.setHeaders(response, added),
                    ),
            };
        });
    }

    loadVerifier(keys: Array.NonEmptyReadonlyArray<VerifyingKey>) {
        const { algorithm, tag } = this;
        return Effect.gen({ self: this }, function* () {
            const { digest } = yield* Digest.Digest;
            const held = yield* Effect.forEach(keys, (input) => this.#load(input));
            const candidatesOf = (keyid: string | undefined) =>
                keyid === undefined
                    ? held
                    : Array.match(
                          held.filter((key) => key.keyid === keyid),
                          { onEmpty: () => held.filter((key) => key.keyid === undefined), onNonEmpty: Function.identity },
                      );
            const check = <E>({ headers, arrayBuffer }: { readonly headers: Headers.Headers; readonly arrayBuffer: Effect.Effect<ArrayBuffer, E> }, descriptor: MessageDescriptor, { tolerance = '5 minutes' }: Tolerance = {}) =>
                Effect.gen({ self: this }, function* () {
                    const policy = { algorithms: [algorithm], requiredComponents: this.#covered, requiredParameters: ['created'], now: DateTime.toEpochSeconds(yield* DateTime.now), clockSkew: Number.MAX_SAFE_INTEGER };
                    const inputs = yield* dictionaryOf(headers, 'signature-input');
                    const verified = yield* Effect.forEach(
                        Array.filter(inputs, ([label]) => this.label === undefined || (label.startsWith(this.label) && labelSuffix.test(label.slice(this.label.length)))),
                        ([label, [, claims]]) =>
                            attempt((run) =>
                                verifySignature(descriptor, {
                                    label,
                                    policy,
                                    resolveVerifier: ({ parameters: { keyid } }) => ({
                                        algorithm,
                                        verify: (data, signature) =>
                                            run(
                                                Effect.map(
                                                    Effect.findFirst(candidatesOf(keyid), (key) => key.verify(signature, data)),
                                                    Option.isSome,
                                                ),
                                            ),
                                    }),
                                }),
                            ).pipe(
                                Effect.catchIf(isSignatureError, (error) => HttpError.of({ _tag: error.code === 'PolicyViolation' && (claims.get('alg') ?? algorithm) !== algorithm ? 'Mismatch' : refusals[error.code] }, 'signature', error)),
                                Effect.filterOrFail(
                                    ({ parameters }) => tag === undefined || parameters.tag === tag,
                                    () => HttpError.of({ _tag: 'Mismatch' }, 'signature'),
                                ),
                                Effect.tap(({ parameters: { created, expires } }) =>
                                    HttpError.rejectStale('signature', Duration.fromInputUnsafe(tolerance), { issued: Option.map(Option.fromUndefinedOr(created), DateTime.fromEpochSeconds), expires: Option.map(Option.fromUndefinedOr(expires), DateTime.fromEpochSeconds) }),
                                ),
                                Effect.flip,
                            ),
                    ).pipe(Effect.flip, Effect.mapError(Array.match({ onEmpty: () => HttpError.of({ _tag: 'Unsigned' }, 'signature'), onNonEmpty: Array.max(closest) })));
                    yield* this.#digest.pipe(
                        Option.map(
                            Effect.fnUntraced(function* (covered) {
                                const expected = yield* Option.fromUndefinedOr((yield* dictionaryOf(headers, 'content-digest')).get(covered.name)).pipe(
                                    Option.map(([value]) => value),
                                    Option.filter((value) => value instanceof ArrayBuffer),
                                    Effect.fromOption(() => HttpError.of({ _tag: 'Unsigned' }, 'content-digest')),
                                );
                                const actual = yield* digest(covered.algorithm, new Uint8Array(yield* arrayBuffer));
                                yield* Mac.timingSafeEqual(actual, new Uint8Array(expected)) ? Effect.void : HttpError.of({ _tag: 'Mismatch' }, 'content-digest');
                            }),
                        ),
                        Effect.transposeOption,
                    );
                    return Struct.pick(verified, ['label', 'components', 'parameters']);
                });
            return {
                verify: (request: HttpServerRequest.HttpServerRequest, options?: Tolerance) => check(request, requestOf(request), options),
                verifyResponse: (response: HttpClientResponse.HttpClientResponse, options?: Tolerance) => check(response, { kind: 'response', status: response.status, fields: fieldsOf(response.headers), request: requestOf(response.request) }, options),
            };
        });
    }

    #load(input: VerifyingKey): Effect.Effect<LoadedKey, CryptoError.CryptoError, Services> {
        const { keyid, key } = Predicate.hasProperty(input, 'key') ? input : { keyid: undefined, key: input };
        const { name, decodeText, decodeJwk } = keyDecoders[this.algorithm];
        return Effect.gen(function* () {
            const [mac, signature, material] = yield* Effect.all([
                Mac.Mac,
                Signature.Signature,
                Match.value(key).pipe(
                    Match.whenOr(Mac.isKey, Signature.isPrivateKey, Signature.isPublicKey, (held): Effect.Effect<Material, CryptoError.CryptoError> => (held.algorithm.name === name ? Effect.succeed(held) : invalidKey(name, held.algorithm.name))),
                    Match.when(Redacted.isRedacted, (secret) => decodeText(Redacted.value(secret))),
                    Match.orElse(decodeJwk),
                ),
            ]);
            const identity = keyid === undefined ? {} : { keyid };
            return yield* Match.value(material).pipe(
                Match.when(Mac.isKey, (secret) => Effect.succeed<LoadedKey>({ ...identity, sign: (data) => mac.sign(secret, data), verify: (signed, data) => mac.verify(secret, signed, data) })),
                Match.when(Signature.isPrivateKey, (secret) => Effect.map(signature.publicKeyOf(secret), (shared): LoadedKey => ({ ...identity, sign: (data) => signature.sign(secret, data), verify: (signed, data) => signature.verify(shared, signed, data) }))),
                Match.orElse((shared) => Effect.succeed<LoadedKey>({ ...identity, verify: (signed, data) => signature.verify(shared, signed, data) })),
            );
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const closest = Order.mapInput(Order.Number, (miss: CryptoError.CryptoError | HttpError) => (CryptoError.isCryptoError(miss) ? 3 : HttpError.fields.reason.matchOrElse(miss.reason, { Mismatch: () => 1, Stale: () => 2 }, () => 0)));

// --- [KEYS]

const invalidKey = (expected: string, actual: string) => Effect.fail(new CryptoError.CryptoError({ module: 'MessageSignature', method: 'load', reason: new CryptoError.InvalidKey({ description: `expected ${expected} key, received ${actual}` }) }));

const statesEd25519 = (der: string) =>
    Base64.decode(der.replaceAll(/\s/gv, '')).pipe(
        Result.getSuccess,
        Option.exists((bytes) => Hex.encode(bytes).includes('06032b6570')),
    );

const keyDecoders: Record.ReadonlyRecord<MessageSignature['algorithm'], KeyDecoder> = {
    ...Record.map(signatureAlgorithms, (spec: Signature.Algorithm): KeyDecoder => ({
        name: spec.name,
        decodeText: (text) => {
            const { label = 'text holding no PEM block', der = '' } = pemBlock.exec(text)?.groups ?? {};
            return Option.match(Record.get(pemDecoders, label), { onNone: () => invalidKey(`PEM ${Record.keys(pemDecoders).join(', ')}`, label), onSome: (decode) => (spec._tag === 'Ed25519' && !statesEd25519(der) ? invalidKey(spec.name, 'PEM key of another algorithm') : decode(spec, text)) });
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

const dictionaryOf = (headers: Headers.Headers, name: string) => Effect.fromOption(Headers.get(headers, name), () => HttpError.of({ _tag: 'Unsigned' }, name)).pipe(Effect.flatMap((raw) => Effect.try({ try: () => parseDictionary(raw), catch: HttpError.from({ _tag: 'Unsigned' }, name) })));

const attempt = <A>(operation: (run: <B>(effect: Effect.Effect<B, CryptoError.CryptoError>) => Promise<B>) => Promise<A>): Effect.Effect<A, CryptoError.CryptoError | SignatureError> =>
    Effect.contextWith((context: Context.Context<never>) => Effect.tryPromise({ try: (signal) => operation((effect) => Effect.runPromiseWith(context)(effect, { signal })), catch: (thrown) => new Cause.UnknownError(thrown) })).pipe(
        Effect.catch(({ cause }) => (isSignatureError(cause) || CryptoError.isCryptoError(cause) ? Effect.fail(cause) : Effect.die(cause))),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { MessageSignature };
