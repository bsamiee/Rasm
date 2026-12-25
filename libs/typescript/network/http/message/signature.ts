import { Array, Cause, Context, DateTime, Duration, Effect, Equivalence, Function, Layer, Match, Option, Order, Predicate, Record, Redacted, Result, Schema, String, Struct } from 'effect';
import { CryptoError, Digest, KeyFormat, Mac, Signature } from 'effect/crypto';
import { Base64, Hex } from 'effect/encoding';
import { Headers, type HttpBody, HttpClient, HttpClientError, HttpClientRequest, type HttpClientResponse, HttpEffect, HttpRouter, type HttpServerError, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { component, componentIdentity, createSignature, isSignatureError, type MessageDescriptor, type RequestDescriptor, type SignatureError, type SignatureErrorCode, type VerifiedSignature, verifySignature } from 'http-message-sig';
import { type BareItem, type InnerList, isValidKeyStr, parseDictionary, serializeDictionary } from 'structured-headers';
import { HttpError } from '#/errors';
import { bodyBytes } from '#/message/body-bytes';
import { DeltaSeconds } from '#/message/delta-seconds';
import { withDefault } from '#/with-default';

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
const mismatchCodes: ReadonlySet<SignatureErrorCode> = new Set(['AlgorithmMismatch', 'VerificationFailed', 'ResolverFailed']);
const failureStages: readonly HttpError['reason']['_tag'][] = ['Unsigned', 'Mismatch', 'Stale'];

// --- [TYPES] ---------------------------------------------------------------------------

type KeyMaterial = Signature.PrivateKey | Signature.PublicKey | Mac.Key;
type KeyInput<Key> = Key | { readonly keyid?: string | undefined; readonly key: Key };
type SigningKey = KeyInput<Redacted.Redacted<string> | KeyFormat.JsonWebKey | Signature.PrivateKey | Mac.Key>;
type VerifyingKey = SigningKey | KeyInput<Signature.PublicKey>;
type LoadedKey = { readonly keyid: string | undefined; readonly sign?: (data: Uint8Array) => Effect.Effect<Uint8Array, CryptoError.CryptoError>; readonly verify: (signature: Uint8Array, data: Uint8Array) => Effect.Effect<boolean, CryptoError.CryptoError> };
type KeyDecoder = { readonly name: string; readonly decodeText: (text: string) => Effect.Effect<KeyMaterial, CryptoError.CryptoError>; readonly decodeJwk: (jwk: KeyFormat.JsonWebKey) => Effect.Effect<KeyMaterial, CryptoError.CryptoError> };
type Services = Mac.Mac | Signature.Signature | Digest.Digest;
interface Tolerance {
    readonly tolerance?: Duration.Input | undefined;
}
interface Acceptance<E, R> {
    readonly accept?: ((signature: VerifiedSignature) => Effect.Effect<void, E, R>) | undefined;
}

class MessageSignature extends Schema.Class<MessageSignature, { readonly brand: unique symbol }>('MessageSignature')({
    algorithm: Schema.Literals([...Record.keys(signatureAlgorithms), 'hmac-sha256']),
    label: Schema.String.check(Schema.makeFilter(isValidKeyStr, { expected: 'RFC 8941 dictionary key' })).pipe(Schema.optionalKey),
    components: withDefault(Schema.Array(Schema.Union([Schema.String, Schema.Struct({ name: Schema.String, parameters: Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Finite, Schema.Boolean])) })])), ['@method', '@target-uri']),
    contentDigest: withDefault(Schema.Literals([...Record.keys(digestAlgorithms), false]), 'sha-256'),
    tag: Schema.String.pipe(Schema.optionalKey),
    expires: Schema.DurationFromString.pipe(Schema.decodeTo(Schema.toType(DeltaSeconds)), Schema.optionalKey),
}) {
    static readonly layerClient = ({ keys, ...policy }: ConstructorParameters<typeof MessageSignature>[0] & { readonly keys: Array.NonEmptyReadonlyArray<SigningKey> }): Layer.Layer<HttpClient.HttpClient, CryptoError.CryptoError, HttpClient.HttpClient | Services> =>
        Effect.all([HttpClient.HttpClient, MessageSignature.make(policy).loadSigner(keys)]).pipe(
            Effect.map(([http, { sign }]) => HttpClient.mapRequestEffect(http, (request) => Effect.mapError(sign(request), (cause) => new HttpClientError.HttpClientError({ reason: new HttpClientError.EncodeError({ request, cause, description: cause.message }) })))),
            Layer.effect(HttpClient.HttpClient),
        );

    static readonly verified = Context.Service<VerifiedSignature>('@rasm/http/message/signature');

    static readonly layerMiddleware = <E = never, R = never>({
        keys,
        tolerance,
        accept,
        ...policy
    }: ConstructorParameters<typeof MessageSignature>[0] & Tolerance & Acceptance<E, R> & { readonly keys: Array.NonEmptyReadonlyArray<VerifyingKey> }): Layer.Layer<
        HttpRouter.Request.From<'Requires' | 'GlobalRequires', VerifiedSignature>,
        CryptoError.CryptoError,
        HttpRouter.HttpRouter | Services | HttpRouter.Request.From<'GlobalRequires', Exclude<R, HttpRouter.GlobalProvided>> | HttpRouter.Request.From<'GlobalError', CryptoError.CryptoError | HttpError | HttpServerError.HttpServerError | E>
    > => {
        const signature = MessageSignature.make(policy);
        return HttpRouter.middleware<{ provides: VerifiedSignature }>()(
            Effect.map(
                signature.loadVerifier(keys, { accept }),
                ({ verify }) =>
                    (app) =>
                        Effect.provideServiceEffect(
                            app,
                            MessageSignature.verified,
                            HttpServerRequest.HttpServerRequest.use((request) => verify(request, { tolerance })).pipe(Effect.tapErrorTag('HttpError', () => HttpEffect.appendPreResponseHandler((_, response) => Effect.succeed(HttpServerResponse.setHeader(response, 'accept-signature', signature.#acceptSignature))))),
                        ),
            ),
            { global: true },
        );
    };

    readonly #digest = Option.map(
        Option.liftPredicate(this.contentDigest, (name) => name !== false),
        (name) => ({ name, algorithm: digestAlgorithms[name] }),
    );

    readonly #coveredComponents = Array.dedupeWith(
        [
            ...this.components.map((field) => (Predicate.isString(field) ? component(field) : component(field.name, field.parameters))),
            ...Option.toArray(this.#digest).flatMap(({ name }) => (this.components.map(componentIdentity).includes(componentIdentity(component('content-digest', { key: name }))) ? [] : [component('content-digest')])),
        ],
        Equivalence.mapInput(String.Equivalence, componentIdentity),
    );

    get #acceptSignature(): string {
        const { algorithm, label = 'sig1', tag, expires } = this;
        const definedParameters = (parameters: Record.ReadonlyRecord<string, BareItem | undefined>) => new Map(Record.toEntries(Record.filter(parameters, Predicate.isNotUndefined)));
        const requested: InnerList = [this.#coveredComponents.map(({ name, parameters }) => [name, definedParameters(parameters)]), definedParameters({ created: true, expires: expires && true, alg: algorithm, tag })];
        return serializeDictionary({ [label]: requested });
    }

    loadSigner(keys: Array.NonEmptyReadonlyArray<SigningKey>) {
        const { algorithm, expires, label = 'sig1', tag } = this;
        return Effect.gen({ self: this }, function* () {
            const { digest } = yield* Digest.Digest;
            const signers = yield* Effect.forEach(keys, (input) => Effect.flatMap(loadKey(algorithm, input), ({ sign, keyid }) => (sign === undefined ? invalidKey('private or shared', 'public key') : Effect.succeed({ keyid, sign }))));
            const signatureHeaders = Effect.fnUntraced({ self: this }, function* ({ headers, body }: { readonly headers: Headers.Headers; readonly body: HttpBody.HttpBody }, describe: (fields: ReturnType<typeof fieldsOf>) => MessageDescriptor, nonce: string | undefined) {
                const now = yield* DateTime.now;
                const digestField = yield* this.#digest.pipe(
                    Option.map(({ name, algorithm: hash }) =>
                        bodyBytes(body).pipe(
                            Effect.flatMap((bytes) => digest(hash, bytes)),
                            Effect.flatMap((bytes) => extendDictionary(headers, 'content-digest', serializeDictionary({ [name]: new Uint8Array(bytes) }))),
                        ),
                    ),
                    Effect.transposeOption,
                );
                const digestHeaders = Headers.fromInput({ 'content-digest': Option.getOrUndefined(digestField) });
                const descriptor = describe(fieldsOf(Headers.merge(headers, digestHeaders)));
                const parameters = { created: DateTime.toEpochSeconds(now), ...(expires !== undefined && { expires: DateTime.toEpochSeconds(DateTime.addDuration(now, expires)) }), alg: algorithm, ...(tag !== undefined && { tag }), ...(nonce !== undefined && { nonce }) };
                const signatures = yield* Effect.forEach(signers, ({ sign, keyid }, index) =>
                    attempt((run) => createSignature(descriptor, { label: signers.length === 1 ? label : `${label}_${index + 1}`, components: this.#coveredComponents, parameters: { ...parameters, ...(keyid !== undefined && { keyid }) }, signer: { algorithm, sign: (data) => run(sign(data)) } })),
                ).pipe(Effect.catchIf(isSignatureError, (error) => new Cause.IllegalArgumentError(error.message)));
                const signature = yield* extendDictionary(headers, 'signature', signatures.map(Struct.get('signature')).join(', '));
                const input = yield* extendDictionary(headers, 'signature-input', signatures.map(Struct.get('signatureInput')).join(', '));
                return Headers.merge(digestHeaders, Headers.fromInput({ signature, 'signature-input': input }));
            });
            return {
                sign: (request: HttpClientRequest.HttpClientRequest, { nonce }: { readonly nonce?: string | undefined } = {}) =>
                    Effect.map(
                        signatureHeaders(request, (fields) => ({ ...requestOf(request), fields }), nonce),
                        (addedHeaders) => HttpClientRequest.setHeaders(request, addedHeaders),
                    ),
                signResponse: (response: HttpServerResponse.HttpServerResponse, { nonce, request }: { readonly nonce?: string | undefined; readonly request?: HttpServerRequest.HttpServerRequest | undefined } = {}) =>
                    Effect.map(
                        signatureHeaders(response, (fields) => ({ kind: 'response', status: response.status, fields, ...(request !== undefined && { request: requestOf(request) }) }), nonce),
                        (addedHeaders) => HttpServerResponse.setHeaders(response, addedHeaders),
                    ),
            };
        });
    }

    loadVerifier<E = never, R = never>(keys: Array.NonEmptyReadonlyArray<VerifyingKey>, { accept = () => Effect.void }: Acceptance<E, R> = {}) {
        const { algorithm, tag } = this;
        return Effect.gen({ self: this }, function* () {
            const { digest } = yield* Digest.Digest;
            const loadedKeys = yield* Effect.forEach(keys, (input) => loadKey(algorithm, input));
            const candidatesOf = (keyid: string | undefined) =>
                keyid === undefined
                    ? loadedKeys
                    : Array.match(
                          loadedKeys.filter((key) => key.keyid === keyid),
                          { onEmpty: () => loadedKeys.filter((key) => key.keyid === undefined), onNonEmpty: Function.identity },
                      );
            const check = <EBody>({ headers, arrayBuffer }: { readonly headers: Headers.Headers; readonly arrayBuffer: Effect.Effect<ArrayBuffer, EBody> }, descriptor: MessageDescriptor, { tolerance = '5 minutes' }: Tolerance = {}) =>
                Effect.gen({ self: this }, function* () {
                    const policy = { algorithms: [algorithm], requiredComponents: this.#coveredComponents, requiredParameters: ['created'], now: DateTime.toEpochSeconds(yield* DateTime.now), clockSkew: Number.MAX_SAFE_INTEGER };
                    const inputs = yield* dictionaryOf(headers, 'signature-input');
                    const verifications = yield* Effect.forEach(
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
                                Effect.catchIf(isSignatureError, (error) => HttpError.of({ _tag: mismatchCodes.has(error.code) || (error.code === 'PolicyViolation' && (claims.get('alg') ?? algorithm) !== algorithm) ? 'Mismatch' : 'Unsigned' }, 'signature', error)),
                                Effect.filterOrFail(
                                    ({ parameters }) => tag === undefined || parameters.tag === tag,
                                    () => HttpError.of({ _tag: 'Mismatch' }, 'signature'),
                                ),
                                Effect.tap(({ parameters: { created, expires } }) =>
                                    HttpError.rejectStale('signature', Duration.fromInputUnsafe(tolerance), { issued: Option.map(Option.fromUndefinedOr(created), DateTime.fromEpochSeconds), expires: Option.map(Option.fromUndefinedOr(expires), DateTime.fromEpochSeconds) }),
                                ),
                                Effect.flip,
                            ),
                    ).pipe(Effect.flip, Effect.mapError(Array.match({ onEmpty: () => HttpError.of({ _tag: 'Unsigned' }, 'signature'), onNonEmpty: Array.max(byFailureStage) })));
                    yield* accept(verifications);
                    yield* this.#digest.pipe(
                        Option.map(
                            Effect.fnUntraced(function* ({ name, algorithm: hash }) {
                                const expected = yield* Option.fromUndefinedOr((yield* dictionaryOf(headers, 'content-digest')).get(name)).pipe(
                                    Option.map(([value]) => value),
                                    Option.filter((value) => value instanceof ArrayBuffer),
                                    Effect.fromOption(() => HttpError.of({ _tag: 'Unsigned' }, 'content-digest')),
                                );
                                const actual = yield* digest(hash, new Uint8Array(yield* arrayBuffer));
                                yield* Mac.timingSafeEqual(actual, new Uint8Array(expected)) ? Effect.void : HttpError.of({ _tag: 'Mismatch' }, 'content-digest');
                            }),
                        ),
                        Effect.transposeOption,
                    );
                    return verifications;
                });
            return {
                verify: (request: HttpServerRequest.HttpServerRequest, options?: Tolerance) => check(request, requestOf(request), options),
                verifyResponse: (response: HttpClientResponse.HttpClientResponse, options?: Tolerance) => check(response, { kind: 'response', status: response.status, fields: fieldsOf(response.headers), request: requestOf(response.request) }, options),
            };
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const byFailureStage = Order.mapInput(Order.Number, (failure: CryptoError.CryptoError | HttpError) => (CryptoError.isCryptoError(failure) ? failureStages.length : failureStages.indexOf(failure.reason._tag)));

// --- [KEYS]

const invalidKey = (expected: string, actual: string) => Effect.fail(new CryptoError.CryptoError({ module: 'MessageSignature', method: 'load', reason: new CryptoError.InvalidKey({ description: `expected ${expected} key, received ${actual}` }) }));

const isEd25519Key = (der: string) =>
    Base64.decode(der.replaceAll(/\s/gv, '')).pipe(
        Result.getSuccess,
        Option.exists((bytes) => Hex.encode(bytes).includes('06032b6570')),
    );

const keyDecoders: Record.ReadonlyRecord<MessageSignature['algorithm'], KeyDecoder> = {
    ...Record.map(signatureAlgorithms, (spec: Signature.Algorithm): KeyDecoder => ({
        name: spec.name,
        decodeText: (text) => {
            const { label = 'text holding no PEM block', der = '' } = pemBlock.exec(text)?.groups ?? {};
            return Option.match(Record.get(pemDecoders, label), { onNone: () => invalidKey(`PEM ${Record.keys(pemDecoders).join(', ')}`, label), onSome: (decode) => (spec._tag === 'Ed25519' && !isEd25519Key(der) ? invalidKey(spec.name, 'PEM key of another algorithm') : decode(spec, text)) });
        },
        decodeJwk: (jwk) => (jwk.d === undefined ? KeyFormat.decodePublic(KeyFormat.jwk, spec, jwk) : KeyFormat.decodePrivate(KeyFormat.jwk, spec, jwk)),
    })),
    'hmac-sha256': { name: Mac.hmacSha256.name, decodeText: (text) => Mac.key(Mac.hmacSha256, encoder.encode(text)), decodeJwk: (jwk) => KeyFormat.decodeSecret(KeyFormat.jwk, Mac.hmacSha256, jwk) },
};

const loadKey = Effect.fnUntraced(function* (algorithm: MessageSignature['algorithm'], input: VerifyingKey) {
    const { keyid, key } = Predicate.hasProperty(input, 'key') ? input : { keyid: undefined, key: input };
    const { name, decodeText, decodeJwk } = keyDecoders[algorithm];
    const [mac, signature] = yield* Effect.all([Mac.Mac, Signature.Signature]);
    const material = yield* Match.value(key).pipe(
        Match.whenOr(Mac.isKey, Signature.isPrivateKey, Signature.isPublicKey, (loaded): Effect.Effect<KeyMaterial, CryptoError.CryptoError> => (loaded.algorithm.name === name ? Effect.succeed(loaded) : invalidKey(name, loaded.algorithm.name))),
        Match.when(Redacted.isRedacted, (secret) => decodeText(Redacted.value(secret))),
        Match.orElse(decodeJwk),
    );
    return yield* Match.value(material).pipe(
        Match.when(Mac.isKey, (secret) => Effect.succeed<LoadedKey>({ keyid, sign: (data) => mac.sign(secret, data), verify: (signatureBytes, data) => mac.verify(secret, signatureBytes, data) })),
        Match.when(Signature.isPrivateKey, (secret) => Effect.map(signature.publicKeyOf(secret), (publicKey): LoadedKey => ({ keyid, sign: (data) => signature.sign(secret, data), verify: (signatureBytes, data) => signature.verify(publicKey, signatureBytes, data) }))),
        Match.orElse((publicKey) => Effect.succeed<LoadedKey>({ keyid, verify: (signatureBytes, data) => signature.verify(publicKey, signatureBytes, data) })),
    );
});

// --- [MESSAGES]

const fieldsOf = (headers: Headers.Headers) => Array.flatMap(Record.toEntries(headers), ([name, value]) => (Predicate.isString(value) ? [{ name, value }] : []));

const requestOf = (request: HttpClientRequest.HttpClientRequest | HttpServerRequest.HttpServerRequest): RequestDescriptor => {
    const [url, sentUrl] = HttpClientRequest.isHttpClientRequest(request) ? [HttpClientRequest.toUrl(request), request.url] : [HttpServerRequest.toURL(request.modify({ url: request.originalUrl })), request.originalUrl];
    const { origin, requestTarget } = Option.match(url, { onNone: () => ({ origin: '', requestTarget: sentUrl }), onSome: ({ origin: host, pathname, search }) => ({ origin: host, requestTarget: `${pathname}${search}` }) });
    return { kind: 'request', method: request.method, targetUri: `${origin}${requestTarget}`, requestTarget, fields: fieldsOf(request.headers) };
};

const dictionaryOf = (headers: Headers.Headers, name: string) => Effect.fromOption(Headers.get(headers, name), () => HttpError.of({ _tag: 'Unsigned' }, name)).pipe(Effect.flatMap((raw) => Effect.try({ try: () => parseDictionary(raw), catch: HttpError.from({ _tag: 'Unsigned' }, name) })));

const extendDictionary = (headers: Headers.Headers, name: string, members: string) =>
    dictionaryOf(headers, name).pipe(
        Effect.map((existing) => {
            const extended = serializeDictionary(new Map([...existing, ...parseDictionary(members)]));
            return extended === serializeDictionary(existing) ? (headers[name] ?? extended) : extended;
        }),
        Effect.orElseSucceed(() => members),
    );

const attempt = <A>(operation: (run: <B>(effect: Effect.Effect<B, CryptoError.CryptoError>) => Promise<B>) => Promise<A>): Effect.Effect<A, CryptoError.CryptoError | SignatureError> =>
    Effect.contextWith((context: Context.Context<never>) => Effect.tryPromise({ try: (signal) => operation((effect) => Effect.runPromiseWith(context)(effect, { signal })), catch: (thrown) => new Cause.UnknownError(thrown) })).pipe(
        Effect.catch(({ cause }) => (isSignatureError(cause) || CryptoError.isCryptoError(cause) ? Effect.fail(cause) : Effect.die(cause))),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { MessageSignature };
