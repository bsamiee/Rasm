import { Array, Cause, Data, DateTime, Duration, Effect, Equivalence, Exit, Function, Match, Option, Order, Predicate, Record, Redacted, Result, String, Struct } from 'effect';
import { CryptoError, Digest, KeyFormat, Mac, Signature } from 'effect/crypto';
import { Headers } from 'effect/http';
import { component, componentIdentity, createSignature, isSignatureError, type RequestDescriptor, type SignatureComponent, type SignatureError, type SignatureFields, type VerifiedSignature, verifySignature } from 'http-message-sig';
import { isValidKeyStr, parseDictionary, serializeDictionary } from 'structured-headers';
import type { Endpoint } from '#/endpoint';
import { WebhookError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type AsymmetricAlgorithm = keyof typeof asymmetricAlgorithms;
type Algorithm = 'hmac-sha256' | AsymmetricAlgorithm;
type ContentDigestAlgorithm = keyof typeof digestAlgorithms;
type KeyMaterial<Alg extends Algorithm> = Redacted.Redacted<string> | KeyFormat.JsonWebKey | (Alg extends AsymmetricAlgorithm ? Signature.PrivateKey<(typeof asymmetricAlgorithms)[Alg]> | Signature.PublicKey<(typeof asymmetricAlgorithms)[Alg]> : Mac.Key);
type KeyInput<Alg extends Algorithm> = KeyMaterial<Alg> | { readonly keyid?: string | undefined; readonly key: KeyMaterial<Alg> };

interface Options<Alg extends Algorithm = Algorithm, CD extends ContentDigestAlgorithm | undefined = ContentDigestAlgorithm | undefined> {
    readonly algorithm: Alg;
    readonly label?: string | undefined;
    readonly components?: readonly SignatureComponent[] | undefined;
    readonly contentDigest?: CD;
    readonly tag?: string | undefined;
    readonly expires?: Duration.Input | undefined;
    readonly idHeader?: string | undefined;
}

interface LoadedKey<Alg extends Algorithm = Algorithm, ESign = Alg extends 'hmac-sha256' ? CryptoError.CryptoError : CryptoError.CryptoError | Cause.IllegalArgumentError> {
    readonly keyid: string | undefined;
    readonly algorithm: Alg;
    readonly canSign: boolean;
    readonly sign: (data: Uint8Array) => Effect.Effect<Uint8Array, ESign>;
    readonly verify: (signature: Uint8Array, data: Uint8Array) => Effect.Effect<boolean, CryptoError.CryptoError>;
    readonly digest: ((body: Uint8Array) => Effect.Effect<Uint8Array>) | undefined;
}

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
const privatePemFormats = [
    ['-----BEGIN RSA PRIVATE KEY-----', KeyFormat.pkcs1],
    ['-----BEGIN EC PRIVATE KEY-----', KeyFormat.sec1],
] as const;

// --- [MODELS] --------------------------------------------------------------------------

class HttpSignature<Alg extends Algorithm = Algorithm, CD extends ContentDigestAlgorithm | undefined = ContentDigestAlgorithm | undefined> extends Data.Class<{
    readonly signatureHeader: 'signature';
    readonly algorithm: Alg;
    readonly label: string | undefined;
    readonly components: readonly SignatureComponent[];
    readonly contentDigest: CD;
    readonly tag: string | undefined;
    readonly expires: Duration.Duration | undefined;
    readonly idHeader: string | undefined;
}> {
    // --- [CONSTRUCTORS]

    static make<Alg extends Algorithm, CD extends ContentDigestAlgorithm | undefined = 'sha-256'>(options: Options<Alg, CD>): HttpSignature<Alg, CD>;
    static make(options: Options): HttpSignature {
        const contentDigest = 'contentDigest' in options ? options.contentDigest : 'sha-256';
        const idHeader = options.idHeader?.toLowerCase();
        const base = options.components ?? ['@method', '@target-uri'];
        return new HttpSignature({
            signatureHeader: 'signature',
            algorithm: options.algorithm,
            expires: Option.fromUndefinedOr(options.expires).pipe(
                Option.map((input) =>
                    Result.liftPredicate(
                        Duration.fromInputUnsafe(input),
                        (duration) => Duration.isFinite(duration) && !Duration.isNegative(duration),
                        (duration) => new Cause.IllegalArgumentError(`expires must be a finite non-negative duration, received ${Duration.format(duration)}`),
                    ).pipe(Result.getOrThrow),
                ),
                Option.getOrUndefined,
            ),
            label: Result.liftPredicate(
                options.label,
                (label) => label === undefined || isValidKeyStr(label),
                (label) => new Cause.IllegalArgumentError(`label must be an RFC 8941 structured-field key, received "${label}"`),
            ).pipe(Result.getOrThrow),
            components: Array.dedupeWith(
                [...base, ...(contentDigest === undefined || base.map(componentIdentity).includes(componentIdentity(component('content-digest', { key: contentDigest }))) ? [] : ['content-digest']), ...[idHeader].filter(Predicate.isNotUndefined)],
                Equivalence.mapInput(Equivalence.String, componentIdentity),
            ),
            contentDigest,
            tag: options.tag,
            idHeader,
        });
    }

    static readonly ed25519 = HttpSignature.make({ algorithm: 'ed25519' });
    static readonly ecdsaP256 = HttpSignature.make({ algorithm: 'ecdsa-p256-sha256' });
    static readonly ecdsaP384 = HttpSignature.make({ algorithm: 'ecdsa-p384-sha384' });
    static readonly rsaPssSha512 = HttpSignature.make({ algorithm: 'rsa-pss-sha512' });
    static readonly rsaPkcs1v15Sha256 = HttpSignature.make({ algorithm: 'rsa-v1_5-sha256' });
    static readonly hmacSha256 = HttpSignature.make({ algorithm: 'hmac-sha256' });

    // --- [KEYS]

    loadKey(input: KeyInput<Alg>): Effect.Effect<LoadedKey<Alg>, CryptoError.CryptoError, (Alg extends 'hmac-sha256' ? Mac.Mac : Signature.Signature) | ([CD] extends [undefined] ? never : Digest.Digest)>;
    loadKey(input: KeyInput<Algorithm>): Effect.Effect<LoadedKey, CryptoError.CryptoError, Mac.Mac | Signature.Signature | Digest.Digest> {
        const { keyid, key } = Predicate.hasProperty(input, 'key') ? input : { keyid: undefined, key: input };
        const contentDigest: ContentDigestAlgorithm | undefined = this.contentDigest;
        const resolveDigest = contentDigest === undefined ? Effect.undefined : Effect.map(Digest.Digest, (service) => (body: Uint8Array) => service.digest(digestAlgorithms[contentDigest], body));
        return Match.value<Algorithm>(this.algorithm).pipe(
            Match.when('hmac-sha256', (algorithm) =>
                Effect.gen(function* () {
                    const [digest, mac, loaded] = yield* Effect.all([
                        resolveDigest,
                        Mac.Mac,
                        Match.value(key).pipe(
                            Match.when(Mac.isKey, (existing) => (existing.algorithm.name === Mac.hmacSha256.name ? Effect.succeed(existing) : invalidKey('Mac', Mac.hmacSha256.name, existing.algorithm.name))),
                            Match.whenOr(Signature.isPrivateKey, Signature.isPublicKey, (existing) => invalidKey('Mac', Mac.hmacSha256.name, existing.algorithm.name)),
                            Match.when(Redacted.isRedacted, (secret) => Mac.key(Mac.hmacSha256, encoder.encode(Redacted.value(secret)))),
                            Match.orElse((jwk) => KeyFormat.decodeSecret(KeyFormat.jwk, Mac.hmacSha256, jwk)),
                        ),
                    ]);
                    return { keyid, algorithm, canSign: true, sign: (data: Uint8Array) => mac.sign(loaded, data), verify: (signature: Uint8Array, data: Uint8Array) => mac.verify(loaded, signature, data), digest };
                }),
            ),
            Match.orElse((algorithm) =>
                Effect.gen(function* () {
                    const spec: Signature.Algorithm = asymmetricAlgorithms[algorithm];
                    const [digest, signer, loaded] = yield* Effect.all([
                        resolveDigest,
                        Signature.Signature,
                        Match.value(key).pipe(
                            Match.whenOr(Signature.isPrivateKey, Signature.isPublicKey, (existing): Effect.Effect<Signature.PrivateKey | Signature.PublicKey, CryptoError.CryptoError> => (existing.algorithm.name === spec.name ? Effect.succeed(existing) : invalidKey('Signature', spec.name, existing.algorithm.name))),
                            Match.when(Mac.isKey, (existing) => invalidKey('Signature', spec.name, existing.algorithm.name)),
                            Match.when(Redacted.isRedacted, (secret) => {
                                const text = Redacted.value(secret);
                                return text.includes('-----BEGIN PUBLIC KEY-----') ? KeyFormat.decodePublic(KeyFormat.pem(KeyFormat.spki), spec, text) : KeyFormat.decodePrivate(KeyFormat.pem(privatePemFormats.find(([marker]) => text.includes(marker))?.[1] ?? KeyFormat.pkcs8), spec, text);
                            }),
                            Match.orElse((jwk) => (jwk.d === undefined ? KeyFormat.decodePublic(KeyFormat.jwk, spec, jwk) : KeyFormat.decodePrivate(KeyFormat.jwk, spec, jwk))),
                        ),
                    ]);
                    const isPrivate = Signature.isPrivateKey(loaded);
                    const publicKey = isPrivate ? yield* signer.publicKeyOf(loaded) : loaded;
                    return {
                        keyid,
                        algorithm,
                        canSign: isPrivate,
                        sign: isPrivate ? (data: Uint8Array) => signer.sign(loaded, data) : () => new Cause.IllegalArgumentError('public key: verifies alone, sign with a shared secret or private key'),
                        verify: (signature: Uint8Array, data: Uint8Array) => signer.verify(publicKey, signature, data),
                        digest,
                    };
                }),
            ),
        );
    }

    // --- [PROTOCOL]

    signMessage(keys: Array.NonEmptyReadonlyArray<Pick<LoadedKey<Alg>, 'keyid' | 'algorithm' | 'sign' | 'digest'>>, input: Parameters<Endpoint['protocol']['signMessage']>[1]): Effect.Effect<Headers.Headers, CryptoError.CryptoError | Cause.IllegalArgumentError> {
        return Effect.gen({ self: this }, function* () {
            const created = DateTime.toEpochSeconds(input.now);
            const label = this.label ?? 'sig1';
            const contentDigest = yield* Option.fromUndefinedOr(this.contentDigest).pipe(
                Option.map((algorithm) =>
                    Effect.fromOption(Option.fromUndefinedOr(keys.find((key) => key.digest !== undefined)?.digest), () => new Cause.IllegalArgumentError('content-digest: key was not loaded with a digest service')).pipe(
                        Effect.flatMap((digest) => digest(input.body)),
                        Effect.map((bytes) => serializeDictionary({ [algorithm]: new Uint8Array(bytes) })),
                    ),
                ),
                Effect.transposeOption,
            );
            const extra = Headers.fromInput({ ...(this.idHeader === undefined ? {} : { [this.idHeader]: input.id }), 'content-digest': Option.getOrUndefined(contentDigest) });
            const descriptor = toDescriptor(input.method, input.url, Headers.merge(input.headers, extra));
            const signedFields = yield* Effect.forEach(keys, (key, index) =>
                runAsync<SignatureFields, CryptoError.CryptoError | Cause.IllegalArgumentError>((run) =>
                    createSignature(descriptor, {
                        label: keys.length === 1 ? label : `${label}_${index + 1}`,
                        components: this.components,
                        parameters: {
                            created,
                            ...(this.expires === undefined ? {} : { expires: created + Math.floor(Duration.toSeconds(this.expires)) }),
                            alg: key.algorithm,
                            ...(key.keyid === undefined ? {} : { keyid: key.keyid }),
                            ...(this.tag === undefined ? {} : { tag: this.tag }),
                            ...(this.idHeader === undefined ? { nonce: input.id } : {}),
                        },
                        signer: { algorithm: key.algorithm, sign: (data) => run(key.sign(data)) },
                    }),
                ),
            ).pipe(Effect.catchIf(isSignatureError, ({ message }) => new Cause.IllegalArgumentError(message)));
            return Headers.merge(extra, Headers.fromInput({ signature: signedFields.map(Struct.get('signature')).join(', '), 'signature-input': signedFields.map(Struct.get('signatureInput')).join(', ') }));
        });
    }

    verifyMessage(keys: Array.NonEmptyReadonlyArray<Pick<LoadedKey<Algorithm, unknown>, 'keyid' | 'verify' | 'digest'>>, input: Parameters<Endpoint['protocol']['verifyMessage']>[1]): Effect.Effect<{ readonly id: Option.Option<string> }, CryptoError.CryptoError | WebhookError> {
        return Effect.gen({ self: this }, function* () {
            yield* Effect.fromOption(Headers.get(input.headers, 'signature'), WebhookError.of({ _tag: 'Unsigned' }, 'signature'));
            const nowSeconds = DateTime.toEpochSeconds(input.now);
            const toleranceSeconds = Math.max(0, Math.floor(Duration.toSeconds(input.tolerance)));
            const descriptor = toDescriptor(input.method, input.url, input.headers);
            const candidates = yield* parseHeaderDictionary(input.headers, 'signature-input', 'signature').pipe(
                Effect.map((dictionary) =>
                    dictionary
                        .entries()
                        .filter(([label]) => this.label === undefined || new RegExp(`^${RegExp.escape(this.label)}(?:_[1-9]\\d*)?$`, 'u').test(label))
                        .toArray(),
                ),
                Effect.filterOrFail(Array.isArrayNonEmpty, () => WebhookError.of({ _tag: 'Unsigned' }, 'signature')()),
            );
            const verified = yield* Effect.forEach(candidates, ([label, member]) =>
                runAsync<VerifiedSignature, CryptoError.CryptoError>((run) =>
                    verifySignature(descriptor, {
                        label,
                        policy: { algorithms: [this.algorithm], requiredComponents: this.components, requiredParameters: ['created'], now: nowSeconds, clockSkew: Number.MAX_SAFE_INTEGER },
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
                        WebhookError.of(
                            {
                                _tag: Match.value(error.code).pipe(
                                    Match.withReturnType<'Unsigned' | 'Mismatch'>(),
                                    Match.when(
                                        (code) => code === 'PolicyViolation' && (member[1].get('alg') ?? this.algorithm) !== this.algorithm,
                                        () => 'Mismatch',
                                    ),
                                    Match.whenOr('MissingField', 'MalformedField', 'LabelRequired', 'LabelMismatch', 'DuplicateLabel', 'InvalidComponent', 'DuplicateComponent', 'UnsupportedFeature', 'PolicyViolation', () => 'Unsigned'),
                                    Match.whenOr('AlgorithmMismatch', 'VerificationFailed', 'ResolverFailed', () => 'Mismatch'),
                                    Match.exhaustive,
                                ),
                            },
                            'signature',
                        )(error),
                    ),
                    Effect.filterOrFail(
                        ({ parameters }) => this.tag === undefined || parameters.tag === this.tag,
                        () => WebhookError.of({ _tag: 'Mismatch' }, 'signature')(),
                    ),
                    Effect.flatMap((signed) =>
                        Option.fromUndefinedOr(signed.parameters.created).pipe(
                            Option.match({
                                onNone: () => WebhookError.of({ _tag: 'Unsigned' }, 'signature')(),
                                onSome: (created) =>
                                    Option.firstSomeOf([Option.liftPredicate(created, (epoch) => Math.abs(nowSeconds - epoch) > toleranceSeconds), Option.liftPredicate(signed.parameters.expires ?? Number.POSITIVE_INFINITY, (epoch) => epoch < nowSeconds - toleranceSeconds)]).pipe(
                                        Option.match({
                                            onNone: () => Effect.succeed(signed),
                                            onSome: (stale) => WebhookError.of({ _tag: 'Stale', skew: input.now.pipe(DateTime.distance(DateTime.fromEpochSeconds(stale)), Duration.abs) }, 'signature')(),
                                        }),
                                    ),
                            }),
                        ),
                    ),
                    Effect.flatMap(Effect.fail),
                    Effect.catchTag('WebhookError', Effect.succeed),
                ),
            ).pipe(
                Effect.matchEffect({
                    onSuccess: (errors) =>
                        Array.max(
                            errors,
                            Order.mapInput(Order.Number, ({ reason }: WebhookError) => ['Mismatch', 'Stale'].indexOf(reason._tag)),
                        ),
                    onFailure: (outcome) => (CryptoError.isCryptoError(outcome) ? outcome : Effect.succeed(outcome)),
                }),
            );
            yield* Option.fromUndefinedOr(this.contentDigest).pipe(
                Option.map(
                    Effect.fnUntraced(function* (algorithm: ContentDigestAlgorithm) {
                        const digest = yield* Effect.fromOption(Option.fromUndefinedOr(keys.find((key) => key.digest !== undefined)?.digest), WebhookError.of({ _tag: 'Mismatch' }, 'content-digest'));
                        const expected = yield* Option.fromUndefinedOr((yield* parseHeaderDictionary(input.headers, 'content-digest', 'content-digest')).get(algorithm)).pipe(
                            Option.map(([value]) => value),
                            Option.filter((value) => value instanceof ArrayBuffer),
                            Option.map((buffer) => new Uint8Array(buffer)),
                            Effect.fromOption(WebhookError.of({ _tag: 'Unsigned' }, 'content-digest')),
                        );
                        yield* Effect.filterOrFail(
                            digest(input.body),
                            (actual) => Mac.timingSafeEqual(actual, expected),
                            () => WebhookError.of({ _tag: 'Mismatch' }, 'content-digest')(),
                        );
                    }),
                ),
                Effect.transposeOption,
            );
            return { id: Option.filter(this.idHeader === undefined ? Option.fromUndefinedOr(verified.parameters.nonce) : Headers.get(input.headers, this.idHeader), String.isNonEmpty) };
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const invalidKey = (module: 'Mac' | 'Signature', expected: string, actual: string) => new CryptoError.CryptoError({ module, method: 'key', reason: new CryptoError.InvalidKey({ description: `expected ${expected} key, received ${actual}` }) });

const toDescriptor = (method: string, url: string, headers: Headers.Headers): RequestDescriptor => ({ kind: 'request', method: String.toUpperCase(method), targetUri: url, fields: Array.flatMap(Record.toEntries(headers), ([name, value]) => (Predicate.isString(value) ? [{ name, value }] : [])) });

const parseHeaderDictionary = (headers: Headers.Headers, name: string, subject: string) => Effect.fromOption(Headers.get(headers, name), WebhookError.of({ _tag: 'Unsigned' }, subject)).pipe(Effect.flatMap((raw) => Effect.try({ try: () => parseDictionary(raw), catch: WebhookError.of({ _tag: 'Unsigned' }, subject) })));

const runAsync = Effect.fnUntraced(function* <A, EEffect>(operation: (run: <B>(effect: Effect.Effect<B, EEffect>) => Promise<B>) => Promise<A>): Effect.fn.Return<A, EEffect | SignatureError> {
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
            Option.fromUndefinedOr(failed.cause).pipe(
                Option.match({
                    onSome: Effect.failCause,
                    onNone: () => (isSignatureError(cause) ? Effect.fail(cause) : Effect.die(cause)),
                }),
            ),
        ),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { HttpSignature };
