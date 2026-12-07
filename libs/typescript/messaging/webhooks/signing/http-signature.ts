import { Array, Cause, Data, DateTime, Duration, Effect, Exit, Function, Match, Option, Order, Predicate, Record, Redacted, String, Struct } from 'effect';
import { CryptoError, Digest, KeyFormat, Mac, Signature } from 'effect/crypto';
import { Headers } from 'effect/http';
import { component, componentIdentity, createSignature, isSignatureError, type SignatureComponent, type SignatureError, type SignatureFields, type VerifiedSignature, verifySignature } from 'http-message-sig';
import { isInnerList, isValidKeyStr, parseDictionary, serializeDictionary } from 'structured-headers';
import type { Endpoint } from '#/endpoint';
import { WebhookError } from '#/error';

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
const positiveIndex = /^[1-9]\d*$/u;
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
const failureRanks: Partial<Record<WebhookError['reason']['_tag'], number>> = { Mismatch: 1, Stale: 2 };
const byFailureRank = Order.mapInput(Order.Number, (error: WebhookError) => failureRanks[error.reason._tag] ?? 0);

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
        const expires = Option.fromUndefinedOr(options.expires).pipe(
            Option.map(Duration.fromInputUnsafe),
            Option.map((value) =>
                Option.liftPredicate(value, (duration) => Duration.isFinite(duration) && !Duration.isNegative(duration)).pipe(
                    Option.getOrElse((): never => {
                        throw new Cause.IllegalArgumentError(`expires must be a finite non-negative duration, received ${Duration.format(value)}`);
                    }),
                ),
            ),
            Option.getOrUndefined,
        );
        const label = Option.fromUndefinedOr(options.label).pipe(
            Option.map((value) =>
                Option.liftPredicate(value, isValidKeyStr).pipe(
                    Option.getOrElse((): never => {
                        throw new Cause.IllegalArgumentError(`label must be an RFC 8941 structured-field key, received "${value}"`);
                    }),
                ),
            ),
            Option.getOrUndefined,
        );
        const contentDigest = 'contentDigest' in options ? options.contentDigest : 'sha-256';
        const idHeader = options.idHeader === undefined ? undefined : String.toLowerCase(options.idHeader);
        const base = options.components ?? ['@method', '@target-uri'];
        const identities = new Set(base.map(componentIdentity));
        const needDigest = contentDigest !== undefined && !identities.has(componentIdentity('content-digest')) && !identities.has(componentIdentity(component('content-digest', { key: contentDigest })));
        const needId = idHeader !== undefined && !identities.has(componentIdentity(idHeader)) && !(needDigest && idHeader === 'content-digest');
        const components = needDigest || needId ? [...base, ...(needDigest ? ['content-digest'] : []), ...(needId ? [idHeader] : [])] : base;
        return new HttpSignature({ signatureHeader: 'signature', algorithm: options.algorithm, label, components, contentDigest, tag: options.tag, expires, idHeader });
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
        const { keyid, key: material } = Predicate.hasProperty(input, 'key') ? input : { keyid: undefined, key: input };
        const algorithm: Algorithm = this.algorithm;
        const contentDigest: ContentDigestAlgorithm | undefined = this.contentDigest;
        const resolveDigest = contentDigest === undefined ? Effect.undefined : Effect.map(Digest.Digest, (service) => (body: Uint8Array) => service.digest(digestAlgorithms[contentDigest], body));
        return Match.value(algorithm).pipe(
            Match.when('hmac-sha256', () => loadHmacKey(keyid, material, resolveDigest)),
            Match.orElse((asymmetric) => loadAsymmetricKey(keyid, asymmetric, material, resolveDigest)),
        );
    }

    // --- [PROTOCOL]

    signMessage(keys: Array.NonEmptyReadonlyArray<Pick<LoadedKey<Alg>, 'keyid' | 'algorithm' | 'sign' | 'digest'>>, input: Parameters<Endpoint['protocol']['signMessage']>[1]): Effect.Effect<Headers.Headers, CryptoError.CryptoError | Cause.IllegalArgumentError> {
        return Effect.gen({ self: this }, function* () {
            const created = DateTime.toEpochSeconds(input.now);
            const expires = this.expires === undefined ? undefined : created + Math.floor(Duration.toSeconds(this.expires));
            const baseLabel = this.label ?? 'sig1';
            const { components, contentDigest, tag, idHeader } = this;
            const digestFn = keys.find((key) => key.digest !== undefined)?.digest;
            yield* contentDigest !== undefined && digestFn === undefined ? new Cause.IllegalArgumentError('content-digest: key was not loaded with a digest service') : Effect.void;
            const extra = Headers.fromInput({
                ...(idHeader === undefined ? {} : { [idHeader]: input.id }),
                ...(contentDigest === undefined || digestFn === undefined ? {} : { 'content-digest': serializeDictionary({ [contentDigest]: new Uint8Array(yield* digestFn(input.body)) }) }),
            });
            const descriptor = toDescriptor(input.method, input.url, Headers.merge(input.headers, extra));
            const signedFields = yield* Effect.forEach(keys, (key, index) =>
                runAsync<SignatureFields, CryptoError.CryptoError | Cause.IllegalArgumentError>((run) =>
                    createSignature(descriptor, {
                        label: keys.length === 1 ? baseLabel : `${baseLabel}_${index + 1}`,
                        components,
                        parameters: {
                            created,
                            ...(expires === undefined ? {} : { expires }),
                            alg: key.algorithm,
                            ...(key.keyid === undefined ? {} : { keyid: key.keyid }),
                            ...(tag === undefined ? {} : { tag }),
                            ...(idHeader === undefined ? { nonce: input.id } : {}),
                        },
                        signer: { algorithm: key.algorithm, sign: (data) => run(key.sign(data)) },
                    }),
                ),
            ).pipe(Effect.catchIf(isSignatureError, ({ message }) => new Cause.IllegalArgumentError(message)));
            return Headers.merge(extra, Headers.fromInput({ signature: signedFields.map(Struct.get('signature')).join(', '), 'signature-input': signedFields.map(Struct.get('signatureInput')).join(', ') }));
        });
    }

    verifyMessage(keys: Array.NonEmptyReadonlyArray<Pick<LoadedKey<Algorithm, unknown>, 'keyid' | 'verify' | 'digest'>>, input: Parameters<Endpoint['protocol']['verifyMessage']>[1]): Effect.Effect<{ readonly id: Option.Option<string> }, CryptoError.CryptoError | WebhookError> {
        const nowSeconds = DateTime.toEpochSeconds(input.now);
        const toleranceSeconds = Math.max(0, Math.floor(Duration.toSeconds(input.tolerance)));
        const descriptor = toDescriptor(input.method, input.url, input.headers);
        const digestFn = keys.find((key) => key.digest !== undefined)?.digest;
        const { algorithm, components, contentDigest, label: configuredLabel, tag, idHeader } = this;
        const verifyLabel = (label: string, claimedAlg: unknown): Effect.Effect<VerifiedSignature, CryptoError.CryptoError | WebhookError> =>
            runAsync<VerifiedSignature, CryptoError.CryptoError>((run) =>
                verifySignature(descriptor, {
                    label,
                    policy: { algorithms: [algorithm], requiredComponents: components, requiredParameters: ['created'], now: nowSeconds, clockSkew: Number.MAX_SAFE_INTEGER },
                    resolveVerifier: ({ parameters: { keyid } }) => {
                        const matching = keyid === undefined ? keys : keys.filter((key) => key.keyid === keyid);
                        const active = matching.length > 0 ? matching : keys.filter((key) => key.keyid === undefined);
                        return {
                            algorithm,
                            verify: (data, signature) => run(Effect.findFirst(active, (key) => key.verify(signature, data)).pipe(Effect.map(Option.isSome))),
                        };
                    },
                }),
            ).pipe(
                Effect.catchIf(isSignatureError, (error) => WebhookError.of({ _tag: error.code === 'PolicyViolation' && claimedAlg !== undefined && claimedAlg !== algorithm ? 'Mismatch' : signatureErrorReason(error.code) }, 'signature')(error)),
                Effect.flatMap((verified) => validateVerifiedSignature(verified, tag, input.now, nowSeconds, toleranceSeconds)),
            );
        return Effect.gen(function* () {
            yield* Effect.fromOption(Headers.get(input.headers, 'signature'), WebhookError.of({ _tag: 'Unsigned' }, 'signature'));
            const inputDictionary = yield* parseHeaderDictionary(input.headers, 'signature-input', 'signature');
            const candidateLabels = yield* Array.match(
                inputDictionary
                    .keys()
                    .filter((entry) => configuredLabel === undefined || entry === configuredLabel || (entry.startsWith(`${configuredLabel}_`) && positiveIndex.test(entry.slice(configuredLabel.length + 1))))
                    .toArray(),
                {
                    onEmpty: () => WebhookError.of({ _tag: 'Unsigned' }, 'signature')(),
                    onNonEmpty: Effect.succeed,
                },
            );
            const verified = yield* Effect.forEach(candidateLabels, (label) => {
                const member = inputDictionary.get(label);
                return verifyLabel(label, member !== undefined && isInnerList(member) ? member[1].get('alg') : undefined).pipe(Effect.flatMap(Effect.fail), Effect.catchTag('WebhookError', Effect.succeed));
            }).pipe(
                Effect.matchEffect({
                    onSuccess: (errors) => Array.max(errors, byFailureRank),
                    onFailure: (outcome) => (CryptoError.isCryptoError(outcome) ? outcome : Effect.succeed(outcome)),
                }),
            );
            const id = Option.filter(idHeader === undefined ? Option.fromUndefinedOr(verified.parameters.nonce) : Headers.get(input.headers, idHeader), String.isNonEmpty);
            yield* Option.fromUndefinedOr(contentDigest).pipe(
                Option.match({
                    onNone: () => Effect.void,
                    onSome: (digestAlg) => verifyContentDigest(input.headers, input.body, digestAlg, digestFn),
                }),
            );
            return { id };
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const loadHmacKey = (keyid: string | undefined, material: KeyMaterial<Algorithm>, resolveDigest: Effect.Effect<((body: Uint8Array) => Effect.Effect<Uint8Array>) | undefined, never, Digest.Digest>): Effect.Effect<LoadedKey, CryptoError.CryptoError, Mac.Mac | Digest.Digest> => {
    const resolveKey = Match.value(material).pipe(
        Match.when(Mac.isKey, (existing) => (existing.algorithm.name === Mac.hmacSha256.name ? Effect.succeed(existing) : invalidKey('Mac', Mac.hmacSha256.name, existing.algorithm.name))),
        Match.whenOr(Signature.isPrivateKey, Signature.isPublicKey, (existing) => invalidKey('Mac', Mac.hmacSha256.name, existing.algorithm.name)),
        Match.when(Redacted.isRedacted, (secret) => Mac.key(Mac.hmacSha256, encoder.encode(Redacted.value(secret)))),
        Match.orElse((jwk) => KeyFormat.decodeSecret(KeyFormat.jwk, Mac.hmacSha256, jwk)),
    );
    return Effect.gen(function* () {
        const [digest, mac, loaded] = yield* Effect.all([resolveDigest, Mac.Mac, resolveKey]);
        return { keyid, algorithm: 'hmac-sha256' as const, canSign: true, sign: (data: Uint8Array) => mac.sign(loaded, data), verify: (signature: Uint8Array, data: Uint8Array) => mac.verify(loaded, signature, data), digest };
    });
};

const loadAsymmetricKey = (
    keyid: string | undefined,
    algorithm: AsymmetricAlgorithm,
    material: KeyMaterial<Algorithm>,
    resolveDigest: Effect.Effect<((body: Uint8Array) => Effect.Effect<Uint8Array>) | undefined, never, Digest.Digest>,
): Effect.Effect<LoadedKey, CryptoError.CryptoError, Signature.Signature | Digest.Digest> => {
    const spec: Signature.Algorithm = asymmetricAlgorithms[algorithm];
    const resolveKey: Effect.Effect<Signature.PrivateKey | Signature.PublicKey, CryptoError.CryptoError> = Match.value(material).pipe(
        Match.whenOr(Signature.isPrivateKey, Signature.isPublicKey, (existing) => (existing.algorithm.name === spec.name ? Effect.succeed(existing) : invalidKey('Signature', spec.name, existing.algorithm.name))),
        Match.when(Mac.isKey, (existing) => invalidKey('Signature', spec.name, existing.algorithm.name)),
        Match.when(Redacted.isRedacted, (secret) => {
            const text = Redacted.value(secret);
            return text.includes('-----BEGIN PUBLIC KEY-----') ? KeyFormat.decodePublic(KeyFormat.pem(KeyFormat.spki), spec, text) : KeyFormat.decodePrivate(KeyFormat.pem(privatePemFormats.find(([marker]) => text.includes(marker))?.[1] ?? KeyFormat.pkcs8), spec, text);
        }),
        Match.orElse((jwk) => (jwk.d === undefined ? KeyFormat.decodePublic(KeyFormat.jwk, spec, jwk) : KeyFormat.decodePrivate(KeyFormat.jwk, spec, jwk))),
    );
    return Effect.gen(function* () {
        const [digest, signer, key] = yield* Effect.all([resolveDigest, Signature.Signature, resolveKey]);
        const isPrivate = Signature.isPrivateKey(key);
        const publicKey = isPrivate ? yield* signer.publicKeyOf(key) : key;
        return {
            keyid,
            algorithm,
            canSign: isPrivate,
            sign: isPrivate ? (data: Uint8Array) => signer.sign(key, data) : () => new Cause.IllegalArgumentError('public key: verifies alone, sign with a shared secret or private key'),
            verify: (signature: Uint8Array, data: Uint8Array) => signer.verify(publicKey, signature, data),
            digest,
        };
    });
};

const validateVerifiedSignature = (verified: VerifiedSignature, tag: string | undefined, now: DateTime.Utc, nowSeconds: number, toleranceSeconds: number): Effect.Effect<VerifiedSignature, WebhookError> => {
    const { created, expires } = verified.parameters;
    return Match.value({ tagMismatch: tag !== undefined && verified.parameters.tag !== tag, created }).pipe(
        Match.when({ tagMismatch: true }, () => WebhookError.of({ _tag: 'Mismatch' }, 'signature')()),
        Match.when({ created: Match.number }, ({ created: createdEpoch }) => {
            const staleEpoch = (Math.abs(nowSeconds - createdEpoch) > toleranceSeconds ? createdEpoch : undefined) ?? (Predicate.isNumber(expires) && expires < nowSeconds - toleranceSeconds ? expires : undefined);
            return Option.fromUndefinedOr(staleEpoch).pipe(
                Option.match({
                    onNone: () => Effect.succeed(verified),
                    onSome: (stale) => WebhookError.of({ _tag: 'Stale', skew: now.pipe(DateTime.distance(DateTime.fromEpochSeconds(stale)), Duration.abs) }, 'signature')(),
                }),
            );
        }),
        Match.orElse(() => WebhookError.of({ _tag: 'Unsigned' }, 'signature')()),
    );
};

const verifyContentDigest = Effect.fnUntraced(function* (headers: Headers.Headers, body: Uint8Array, contentDigest: ContentDigestAlgorithm, digestFn: ((body: Uint8Array) => Effect.Effect<Uint8Array>) | undefined): Effect.fn.Return<void, WebhookError> {
    const computeDigest = yield* Effect.fromOption(Option.fromUndefinedOr(digestFn), WebhookError.of({ _tag: 'Mismatch' }, 'content-digest'));
    const digestEntry = (yield* parseHeaderDictionary(headers, 'content-digest', 'content-digest')).get(contentDigest);
    const expectedBytes = yield* Option.fromUndefinedOr(digestEntry).pipe(
        Option.flatMap((entry) => (!isInnerList(entry) && entry[0] instanceof ArrayBuffer ? Option.some(new Uint8Array(entry[0])) : Option.none())),
        Effect.fromOption(WebhookError.of({ _tag: 'Unsigned' }, 'content-digest')),
    );
    yield* Mac.timingSafeEqual(yield* computeDigest(body), expectedBytes) ? Effect.void : WebhookError.of({ _tag: 'Mismatch' }, 'content-digest')();
});

const signatureErrorReason = Match.type<SignatureError['code']>().pipe(
    Match.withReturnType<'Unsigned' | 'Mismatch'>(),
    Match.whenOr('MissingField', 'MalformedField', 'LabelRequired', 'LabelMismatch', 'DuplicateLabel', 'InvalidComponent', 'DuplicateComponent', 'UnsupportedFeature', 'PolicyViolation', () => 'Unsigned'),
    Match.whenOr('AlgorithmMismatch', 'VerificationFailed', 'ResolverFailed', () => 'Mismatch'),
    Match.exhaustive,
);

const invalidKey = (module: 'Mac' | 'Signature', expected: string, actual: string) => new CryptoError.CryptoError({ module, method: 'key', reason: new CryptoError.InvalidKey({ description: `expected ${expected} key, received ${actual}` }) });

const toDescriptor = (method: string, url: string, headers: Headers.Headers) => ({ kind: 'request' as const, method: String.toUpperCase(method), targetUri: url, fields: Array.flatMap(Record.toEntries(headers), ([name, value]) => (Predicate.isString(value) ? [{ name, value }] : [])) });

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
