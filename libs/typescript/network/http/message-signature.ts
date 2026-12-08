import { Array, Cause, Data, DateTime, Duration, Effect, Equivalence, Exit, Function, Match, Option, Order, Predicate, Record, Redacted, Schema, Struct } from 'effect';
import { CryptoError, Digest, KeyFormat, Mac, Signature } from 'effect/crypto';
import { Headers, type HttpClientError, HttpClientRequest, type HttpClientResponse, type HttpServerError, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { component, componentIdentity, createSignature, isSignatureError, type MessageDescriptor, type RequestDescriptor, type SignatureError, type SignatureFields, type VerifiedSignature, verifySignature } from 'http-message-sig';
import { isValidKeyStr, parseDictionary, serializeDictionary } from 'structured-headers';
import { HttpSecurityError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type KeyInput<Material> = Material | { readonly keyid?: string | undefined; readonly key: Material };
type SignOptions = { readonly nonce?: string | undefined; readonly request?: HttpServerRequest.HttpServerRequest | undefined };
type Verifier = {
    readonly keyid: string | undefined;
    readonly algorithm: MessageSignature['algorithm'];
    readonly verify: (signature: Uint8Array, data: Uint8Array) => Effect.Effect<boolean, CryptoError.CryptoError>;
    readonly digest: ((body: Uint8Array) => Effect.Effect<Uint8Array>) | undefined;
};
type Key = Data.TaggedEnum<{
    Signing: Verifier & { readonly sign: (data: Uint8Array) => Effect.Effect<Uint8Array, CryptoError.CryptoError> };
    Verifying: Verifier;
}>;
const Key = Data.taggedEnum<Key>();

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const asymmetricAlgorithms = {
    ed25519: Signature.ed25519,
    'ecdsa-p256-sha256': Signature.ecdsaP256,
    'ecdsa-p384-sha384': Signature.ecdsaP384,
    'rsa-pss-sha512': Signature.rsaPssSha512,
    'rsa-v1_5-sha256': Signature.rsaPkcs1v15Sha256,
} as const;
const digestAlgorithms = { 'sha-256': Digest.sha256, 'sha-512': Digest.sha512 } as const;
const pemLabel = /-----BEGIN (?<label>[^\n\r-]+)-----/u;
const pemDecoders: Record.ReadonlyRecord<string, (spec: Signature.Algorithm, text: string) => Effect.Effect<Signature.PrivateKey | Signature.PublicKey, CryptoError.CryptoError>> = {
    'PUBLIC KEY': (spec, text) => KeyFormat.decodePublic(KeyFormat.pem(KeyFormat.spki), spec, text),
    'PRIVATE KEY': (spec, text) => KeyFormat.decodePrivate(KeyFormat.pem(KeyFormat.pkcs8), spec, text),
    'RSA PRIVATE KEY': (spec, text) => KeyFormat.decodePrivate(KeyFormat.pem(KeyFormat.pkcs1), spec, text),
    'EC PRIVATE KEY': (spec, text) => KeyFormat.decodePrivate(KeyFormat.pem(KeyFormat.sec1), spec, text),
};

// --- [MODELS] --------------------------------------------------------------------------

class MessageSignature extends Schema.Class<MessageSignature, { readonly brand: unique symbol }>('MessageSignature')({
    algorithm: Schema.Literals([...Record.keys(asymmetricAlgorithms), 'hmac-sha256']),
    label: Schema.String.check(Schema.makeFilter(isValidKeyStr, { expected: 'an RFC 8941 dictionary key' })).pipe(Schema.optionalKey),
    components: Schema.Union([Schema.String, Schema.Struct({ name: Schema.String, parameters: Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Finite, Schema.Boolean])) })]).pipe(
        Schema.Array,
        Schema.withDecodingDefaultKey(Effect.succeed(['@method', '@target-uri'])),
        Schema.withConstructorDefault(Effect.succeed(['@method', '@target-uri'])),
    ),
    contentDigest: Schema.Literals([...Record.keys(digestAlgorithms), false]).pipe(Schema.withDecodingDefaultKey(Effect.succeed('sha-256' as const)), Schema.withConstructorDefault(Effect.succeed('sha-256' as const))),
    tag: Schema.String.pipe(Schema.optionalKey),
    expires: Schema.Duration.check(Schema.makeIsBetween({ order: Duration.Order })({ minimum: Duration.zero, maximum: Duration.infinity, exclusiveMaximum: true })).pipe(Schema.optionalKey),
}) {
    // --- [CONSTRUCTORS]

    readonly #covered = Array.dedupeWith([...this.components, ...(this.contentDigest === false || this.components.map(componentIdentity).includes(componentIdentity(component('content-digest', { key: this.contentDigest }))) ? [] : ['content-digest'])], Equivalence.mapInput(Equivalence.String, componentIdentity));

    readonly #labels = this.label === undefined ? undefined : new RegExp(`^${RegExp.escape(this.label)}(?:_[1-9]\\d*)?$`, 'u');

    // --- [KEYS]

    loadKey(input: KeyInput<Signature.PrivateKey | Mac.Key>): Effect.Effect<Data.TaggedEnum.Value<Key, 'Signing'>, CryptoError.CryptoError, Mac.Mac | Signature.Signature | Digest.Digest>;
    loadKey(input: KeyInput<Signature.PublicKey>): Effect.Effect<Data.TaggedEnum.Value<Key, 'Verifying'>, CryptoError.CryptoError, Mac.Mac | Signature.Signature | Digest.Digest>;
    loadKey(input: KeyInput<Redacted.Redacted<string> | KeyFormat.JsonWebKey | Signature.PrivateKey | Signature.PublicKey | Mac.Key>): Effect.Effect<Key, CryptoError.CryptoError, Mac.Mac | Signature.Signature | Digest.Digest>;
    loadKey(input: KeyInput<Redacted.Redacted<string> | KeyFormat.JsonWebKey | Signature.PrivateKey | Signature.PublicKey | Mac.Key>): Effect.Effect<Key, CryptoError.CryptoError, Mac.Mac | Signature.Signature | Digest.Digest> {
        const { keyid, key } = Predicate.hasProperty(input, 'key') ? input : { keyid: undefined, key: input };
        const { contentDigest } = this;
        const digest = contentDigest === false ? Effect.undefined : Effect.map(Digest.Digest, (service) => (body: Uint8Array) => service.digest(digestAlgorithms[contentDigest], body));
        return Match.value(this.algorithm).pipe(
            Match.when('hmac-sha256', (algorithm) =>
                Effect.gen(function* () {
                    const [digests, mac, loaded] = yield* Effect.all([
                        digest,
                        Mac.Mac,
                        Match.value(key).pipe(
                            Match.when(Mac.isKey, (existing) => (existing.algorithm.name === Mac.hmacSha256.name ? Effect.succeed(existing) : invalidKey('Mac', Mac.hmacSha256.name, existing.algorithm.name))),
                            Match.whenOr(Signature.isPrivateKey, Signature.isPublicKey, (existing) => invalidKey('Mac', Mac.hmacSha256.name, existing.algorithm.name)),
                            Match.when(Redacted.isRedacted, (secret) => Mac.key(Mac.hmacSha256, encoder.encode(Redacted.value(secret)))),
                            Match.orElse((jwk) => KeyFormat.decodeSecret(KeyFormat.jwk, Mac.hmacSha256, jwk)),
                        ),
                    ]);
                    return Key.Signing({ keyid, algorithm, sign: (data) => mac.sign(loaded, data), verify: (signature, data) => mac.verify(loaded, signature, data), digest: digests });
                }),
            ),
            Match.orElse((algorithm) =>
                Effect.gen(function* () {
                    const spec: Signature.Algorithm = asymmetricAlgorithms[algorithm];
                    const [digests, signer, loaded] = yield* Effect.all([
                        digest,
                        Signature.Signature,
                        Match.value(key).pipe(
                            Match.whenOr(Signature.isPrivateKey, Signature.isPublicKey, (existing): Effect.Effect<Signature.PrivateKey | Signature.PublicKey, CryptoError.CryptoError> => (existing.algorithm.name === spec.name ? Effect.succeed(existing) : invalidKey('Signature', spec.name, existing.algorithm.name))),
                            Match.when(Mac.isKey, (existing) => invalidKey('Signature', spec.name, existing.algorithm.name)),
                            Match.when(Redacted.isRedacted, (secret) => {
                                const text = Redacted.value(secret);
                                const label = Option.fromNullishOr(pemLabel.exec(text)?.groups?.['label']);
                                return label.pipe(
                                    Option.flatMap((held) => Record.get(pemDecoders, held)),
                                    Option.match({
                                        onNone: () => invalidKey('Signature', `PEM ${Record.keys(pemDecoders).join(', ')}`, Option.getOrElse(label, () => 'text holding no PEM block')),
                                        onSome: (decode) => decode(spec, text),
                                    }),
                                );
                            }),
                            Match.orElse((jwk) => (jwk.d === undefined ? KeyFormat.decodePublic(KeyFormat.jwk, spec, jwk) : KeyFormat.decodePrivate(KeyFormat.jwk, spec, jwk))),
                        ),
                    ]);
                    return yield* Signature.isPrivateKey(loaded)
                        ? Effect.map(signer.publicKeyOf(loaded), (publicKey) => Key.Signing({ keyid, algorithm, sign: (data) => signer.sign(loaded, data), verify: (signature, data) => signer.verify(publicKey, signature, data), digest: digests }))
                        : Effect.succeed(Key.Verifying({ keyid, algorithm, verify: (signature, data) => signer.verify(loaded, signature, data), digest: digests }));
                }),
            ),
        );
    }

    // --- [SIGNING]

    sign(keys: Array.NonEmptyReadonlyArray<Data.TaggedEnum.Value<Key, 'Signing'>>, message: HttpClientRequest.HttpClientRequest, options?: SignOptions): Effect.Effect<HttpClientRequest.HttpClientRequest, CryptoError.CryptoError | Cause.IllegalArgumentError>;
    sign(keys: Array.NonEmptyReadonlyArray<Data.TaggedEnum.Value<Key, 'Signing'>>, message: HttpServerResponse.HttpServerResponse, options?: SignOptions): Effect.Effect<HttpServerResponse.HttpServerResponse, CryptoError.CryptoError | Cause.IllegalArgumentError>;
    sign(
        keys: Array.NonEmptyReadonlyArray<Data.TaggedEnum.Value<Key, 'Signing'>>,
        message: HttpClientRequest.HttpClientRequest | HttpServerResponse.HttpServerResponse,
        options: SignOptions = {},
    ): Effect.Effect<HttpClientRequest.HttpClientRequest | HttpServerResponse.HttpServerResponse, CryptoError.CryptoError | Cause.IllegalArgumentError> {
        return Effect.gen({ self: this }, function* () {
            const created = DateTime.toEpochSeconds(yield* DateTime.now);
            const label = this.label ?? 'sig1';
            const { contentDigest } = this;
            const digested = yield* Option.liftPredicate(contentDigest, Predicate.isString).pipe(
                Option.map((algorithm) =>
                    Effect.all([
                        Effect.fromOption(Option.fromUndefinedOr(keys.find((key) => key.digest !== undefined)?.digest), () => new Cause.IllegalArgumentError('content-digest: key was loaded with no digest service')),
                        Match.value(message.body).pipe(
                            Match.tag('Uint8Array', ({ body }) => Effect.succeed(body)),
                            Match.tag('Empty', () => Effect.succeed(new Uint8Array())),
                            Match.orElse(({ _tag }) => new Cause.IllegalArgumentError(`content-digest: ${_tag} body holds no bytes to digest`)),
                        ),
                    ]).pipe(
                        Effect.flatMap(([digest, body]) => digest(body)),
                        Effect.map((bytes) => serializeDictionary({ [algorithm]: new Uint8Array(bytes) })),
                    ),
                ),
                Effect.transposeOption,
            );
            const extra = Headers.fromInput({ 'content-digest': Option.getOrUndefined(digested) });
            const descriptor: MessageDescriptor = HttpClientRequest.isHttpClientRequest(message)
                ? { ...requestOf(message), fields: fieldsOf(Headers.merge(message.headers, extra)) }
                : { kind: 'response', status: message.status, fields: fieldsOf(Headers.merge(message.headers, extra)), ...(options.request === undefined ? {} : { request: requestOf(options.request) }) };
            const signed = yield* Effect.forEach(keys, (key, index) =>
                bridge<SignatureFields, CryptoError.CryptoError | Cause.IllegalArgumentError>((run) =>
                    createSignature(descriptor, {
                        label: keys.length === 1 ? label : `${label}_${index + 1}`,
                        components: this.#covered,
                        parameters: {
                            created,
                            ...(this.expires === undefined ? {} : { expires: created + Math.floor(Duration.toSeconds(this.expires)) }),
                            alg: key.algorithm,
                            ...(key.keyid === undefined ? {} : { keyid: key.keyid }),
                            ...(this.tag === undefined ? {} : { tag: this.tag }),
                            ...(options.nonce === undefined ? {} : { nonce: options.nonce }),
                        },
                        signer: { algorithm: key.algorithm, sign: (data) => run(key.sign(data)) },
                    }),
                ),
            ).pipe(Effect.catchIf(isSignatureError, ({ message: reason }) => new Cause.IllegalArgumentError(reason)));
            const added = Headers.merge(extra, Headers.fromInput({ signature: signed.map(Struct.get('signature')).join(', '), 'signature-input': signed.map(Struct.get('signatureInput')).join(', ') }));
            return HttpClientRequest.isHttpClientRequest(message) ? HttpClientRequest.setHeaders(message, added) : HttpServerResponse.setHeaders(message, added);
        });
    }

    // --- [VERIFICATION]

    verify(
        keys: Array.NonEmptyReadonlyArray<Key>,
        message: HttpServerRequest.HttpServerRequest | HttpClientResponse.HttpClientResponse,
        tolerance: Duration.Duration,
    ): Effect.Effect<Pick<VerifiedSignature, 'label' | 'components' | 'parameters'>, CryptoError.CryptoError | HttpSecurityError | HttpServerError.HttpServerError | HttpClientError.HttpClientError> {
        return Effect.gen({ self: this }, function* () {
            yield* Effect.fromOption(Headers.get(message.headers, 'signature'), () => unsigned('signature'));
            const now = yield* DateTime.now;
            const nowSeconds = DateTime.toEpochSeconds(now);
            const toleranceSeconds = Math.max(0, Math.floor(Duration.toSeconds(tolerance)));
            const descriptor: MessageDescriptor = HttpServerRequest.TypeId in message ? requestOf(message) : { kind: 'response', status: message.status, fields: fieldsOf(message.headers), request: requestOf(message.request) };
            const candidates = yield* dictionaryOf(message.headers, 'signature-input').pipe(
                Effect.map((dictionary) =>
                    dictionary
                        .entries()
                        .filter(([label]) => this.#labels?.test(label) ?? true)
                        .toArray(),
                ),
                Effect.filterOrFail(Array.isArrayNonEmpty, () => unsigned('signature')),
            );
            const verified = yield* Effect.forEach(candidates, ([label, member]) =>
                bridge<VerifiedSignature, CryptoError.CryptoError>((run) =>
                    verifySignature(descriptor, {
                        label,
                        policy: { algorithms: [this.algorithm], requiredComponents: this.#covered, requiredParameters: ['created'], now: nowSeconds, clockSkew: Number.MAX_SAFE_INTEGER },
                        resolveVerifier: ({ parameters: { keyid } }) => {
                            const active = Array.match(
                                keys.filter((key) => keyid === undefined || key.keyid === keyid),
                                { onEmpty: () => keys.filter((key) => key.keyid === undefined), onNonEmpty: Function.identity },
                            );
                            return { algorithm: this.algorithm, verify: (data, signature) => run(Effect.findFirst(active, (key) => key.verify(signature, data)).pipe(Effect.map(Option.isSome))) };
                        },
                    }),
                ).pipe(
                    Effect.catchIf(isSignatureError, (error) =>
                        Match.value(error.code).pipe(
                            Match.when(
                                (code) => code === 'PolicyViolation' && (member[1].get('alg') ?? this.algorithm) !== this.algorithm,
                                () => mismatch('signature', error),
                            ),
                            Match.whenOr('MissingField', 'MalformedField', 'LabelRequired', 'LabelMismatch', 'DuplicateLabel', 'InvalidComponent', 'DuplicateComponent', 'UnsupportedFeature', 'PolicyViolation', () => unsigned('signature', error)),
                            Match.whenOr('AlgorithmMismatch', 'VerificationFailed', 'ResolverFailed', () => mismatch('signature', error)),
                            Match.exhaustive,
                        ),
                    ),
                    Effect.filterOrFail(
                        ({ parameters }) => this.tag === undefined || parameters.tag === this.tag,
                        () => mismatch('signature'),
                    ),
                    Effect.flatMap((signed) =>
                        Option.match(Option.fromUndefinedOr(signed.parameters.created), {
                            onNone: () => unsigned('signature'),
                            onSome: (created) =>
                                Option.firstSomeOf([Option.liftPredicate(created, (epoch) => Math.abs(nowSeconds - epoch) > toleranceSeconds), Option.liftPredicate(signed.parameters.expires ?? Number.POSITIVE_INFINITY, (epoch) => epoch < nowSeconds - toleranceSeconds)]).pipe(
                                    Option.match({
                                        onNone: () => Effect.succeed(signed),
                                        onSome: (stale) => HttpSecurityError.of({ _tag: 'Stale', skew: now.pipe(DateTime.distance(DateTime.fromEpochSeconds(stale)), Duration.abs) }, 'signature'),
                                    }),
                                ),
                        }),
                    ),
                    Effect.flatMap(Effect.fail),
                    Effect.catchTag('HttpSecurityError', Effect.succeed),
                ),
            ).pipe(
                Effect.matchEffect({
                    onSuccess: (misses) =>
                        Array.max(
                            misses,
                            Order.mapInput(Order.Number, ({ reason }: HttpSecurityError) => HttpSecurityError.fields.reason.matchOrElse(reason, { Mismatch: () => 1, Stale: () => 2 }, () => 0)),
                        ),
                    onFailure: (outcome) => (CryptoError.isCryptoError(outcome) ? outcome : Effect.succeed(outcome)),
                }),
            );
            yield* Option.liftPredicate(this.contentDigest, Predicate.isString).pipe(
                Option.map(
                    Effect.fnUntraced(function* (algorithm) {
                        const digest = yield* Effect.fromOption(Option.fromUndefinedOr(keys.find((key) => key.digest !== undefined)?.digest), () => mismatch('content-digest'));
                        const expected = yield* Option.fromUndefinedOr((yield* dictionaryOf(message.headers, 'content-digest')).get(algorithm)).pipe(
                            Option.map(([value]) => value),
                            Option.filter((value) => value instanceof ArrayBuffer),
                            Option.map((buffer) => new Uint8Array(buffer)),
                            Effect.fromOption(() => unsigned('content-digest')),
                        );
                        const body: Effect.Effect<ArrayBuffer, HttpServerError.HttpServerError | HttpClientError.HttpClientError> = message.arrayBuffer;
                        yield* Effect.flatMap(body, (bytes) => digest(new Uint8Array(bytes))).pipe(
                            Effect.filterOrFail(
                                (actual) => Mac.timingSafeEqual(actual, expected),
                                () => mismatch('content-digest'),
                            ),
                        );
                    }),
                ),
                Effect.transposeOption,
            );
            return Struct.pick(verified, ['label', 'components', 'parameters']);
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const invalidKey = (module: 'Mac' | 'Signature', expected: string, actual: string) => new CryptoError.CryptoError({ module, method: 'key', reason: new CryptoError.InvalidKey({ description: `expected ${expected} key, received ${actual}` }) });

const fieldsOf = (headers: Headers.Headers) => Array.flatMap(Record.toEntries(headers), ([name, value]) => (Predicate.isString(value) ? [{ name, value }] : []));

const requestOf = (request: HttpClientRequest.HttpClientRequest | HttpServerRequest.HttpServerRequest): RequestDescriptor => ({
    kind: 'request',
    method: request.method,
    targetUri: HttpClientRequest.isHttpClientRequest(request)
        ? request.pipe(
              HttpClientRequest.toUrl,
              Option.map(Struct.get('href')),
              Option.getOrElse(() => request.url),
          )
        : HttpServerRequest.toURL(request.modify({ url: request.originalUrl })).pipe(
              Option.map(Struct.get('href')),
              Option.getOrElse(() => request.originalUrl),
          ),
    fields: fieldsOf(request.headers),
});

const unsigned = (subject: string, cause?: unknown) => HttpSecurityError.of({ _tag: 'Unsigned' }, subject, cause);

const mismatch = (subject: string, cause?: unknown) => HttpSecurityError.of({ _tag: 'Mismatch' }, subject, cause);

const dictionaryOf = (headers: Headers.Headers, name: string) => Effect.fromOption(Headers.get(headers, name), () => unsigned(name)).pipe(Effect.flatMap((raw) => Effect.try({ try: () => parseDictionary(raw), catch: (cause) => unsigned(name, cause) })));

const bridge = Effect.fnUntraced(function* <A, EEffect>(operation: (run: <B>(effect: Effect.Effect<B, EEffect>) => Promise<B>) => Promise<A>): Effect.fn.Return<A, EEffect | SignatureError> {
    const runExit = Effect.runPromiseExitWith(yield* Effect.context<never>());
    const failed: { cause?: Cause.Cause<EEffect> } = {};
    const unwrap = <B>(exit: Exit.Exit<B, EEffect>) =>
        Exit.match(exit, {
            onSuccess: Function.identity,
            onFailure: (cause) => {
                failed.cause ??= cause;
                return Promise.reject(new Cause.UnknownError(cause));
            },
        });
    return yield* Effect.tryPromise({
        try: (signal) => operation((effect) => runExit(effect, { signal }).then(unwrap)),
        catch: (thrown) => new Cause.UnknownError(thrown),
    }).pipe(
        Effect.catch(({ cause }): Effect.Effect<never, EEffect | SignatureError> =>
            Option.match(Option.fromUndefinedOr(failed.cause), {
                onSome: Effect.failCause,
                onNone: () => (isSignatureError(cause) ? Effect.fail(cause) : Effect.die(cause)),
            }),
        ),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { MessageSignature };
