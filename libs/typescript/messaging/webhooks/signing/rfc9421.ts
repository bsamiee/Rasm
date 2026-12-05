import { Array, Cause, Data, DateTime, Duration, Effect, Exit, Match, Option, Order, Predicate, Record, Redacted, Result, String, Struct } from 'effect';
import { CryptoError, Digest, KeyFormat, Mac, Signature } from 'effect/crypto';
import { Headers } from 'effect/http';
import { component, componentIdentity, createSignature, isSignatureError, type RequestDescriptor, type SignatureComponent, type SignatureError, type SignatureFields, type VerifiedSignature, verifySignature } from 'http-message-sig';
import { type InnerList, isInnerList, type Item, parseDictionary, serializeDictionary, serializeItem } from 'structured-headers';
import type { Endpoint } from '#/endpoint';
import { WebhookError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface AlgorithmKey {
    readonly 'hmac-sha256': Mac.Key;
    readonly ed25519: Signature.PrivateKey<Signature.Ed25519> | Signature.PublicKey<Signature.Ed25519>;
    readonly 'ecdsa-p256-sha256': Signature.PrivateKey<Signature.Ecdsa<'P-256'>> | Signature.PublicKey<Signature.Ecdsa<'P-256'>>;
    readonly 'ecdsa-p384-sha384': Signature.PrivateKey<Signature.Ecdsa<'P-384'>> | Signature.PublicKey<Signature.Ecdsa<'P-384'>>;
    readonly 'rsa-pss-sha512': Signature.PrivateKey<Signature.RsaPss> | Signature.PublicKey<Signature.RsaPss>;
}
type Algorithm = keyof AlgorithmKey;
type AsymmetricAlgorithm = Exclude<Algorithm, 'hmac-sha256'>;
type ContentDigestAlgorithm = 'sha-256' | 'sha-512';
type SignInput = Parameters<Endpoint['protocol']['signMessage']>[1];
type VerifyInput = Parameters<Endpoint['protocol']['verifyMessage']>[1];
type KeyMaterial<Alg extends Algorithm> = Redacted.Redacted<string> | KeyFormat.JsonWebKey | AlgorithmKey[Alg];
type KeyInput<Alg extends Algorithm> = KeyMaterial<Alg> | { readonly keyid?: string | undefined; readonly key: KeyMaterial<Alg> };

interface LoadedKey<Alg extends Algorithm, ESign> {
    readonly keyid: string | undefined;
    readonly algorithm: Alg;
    readonly canSign: boolean;
    readonly sign: (data: Uint8Array) => Effect.Effect<Uint8Array, ESign>;
    readonly verify: (signature: Uint8Array, data: Uint8Array) => Effect.Effect<boolean, CryptoError.CryptoError>;
    readonly digest: ((body: Uint8Array) => Effect.Effect<Uint8Array>) | undefined;
}

interface VerifyKey {
    readonly keyid: string | undefined;
    readonly verify: (signature: Uint8Array, data: Uint8Array) => Effect.Effect<boolean, CryptoError.CryptoError>;
    readonly digest: ((body: Uint8Array) => Effect.Effect<Uint8Array>) | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const infinityClockSkew = 1e12;
const defaultComponents: readonly SignatureComponent[] = ['@method', '@target-uri'];
const contentDigestIdentity = componentIdentity('content-digest');
const sfKeyPattern = /^[a-z*][a-z0-9_.*-]*$/u;
const asymmetricSpecs: Readonly<Record<AsymmetricAlgorithm, Signature.Algorithm>> = {
    ed25519: Signature.ed25519,
    'ecdsa-p256-sha256': Signature.ecdsaP256,
    'ecdsa-p384-sha384': Signature.ecdsaP384,
    'rsa-pss-sha512': Signature.rsaPssSha512,
};
const pemDecoders = [
    { marker: '-----BEGIN PRIVATE KEY-----', decode: (spec: Signature.Algorithm, text: string) => KeyFormat.decodePrivate(KeyFormat.pem(KeyFormat.pkcs8), spec, text) },
    { marker: '-----BEGIN RSA PRIVATE KEY-----', decode: (spec: Signature.Algorithm, text: string) => KeyFormat.decodePrivate(KeyFormat.pem(KeyFormat.pkcs1), spec, text) },
    { marker: '-----BEGIN EC PRIVATE KEY-----', decode: (spec: Signature.Algorithm, text: string) => KeyFormat.decodePrivate(KeyFormat.pem(KeyFormat.sec1), spec, text) },
    { marker: '-----BEGIN PUBLIC KEY-----', decode: (spec: Signature.Algorithm, text: string) => KeyFormat.decodePublic(KeyFormat.pem(KeyFormat.spki), spec, text) },
] as const;
const digestResolvers = {
    'sha-256': Effect.map(Digest.Digest, (service) => (body: Uint8Array) => service.digest(Digest.sha256, body)),
    'sha-512': Effect.map(Digest.Digest, (service) => (body: Uint8Array) => service.digest(Digest.sha512, body)),
} as const;
const failureRanks: Readonly<Record<WebhookError['reason']['_tag'], number>> = {
    Stale: 2,
    Mismatch: 1,
    Unsigned: 0,
    UnsupportedMediaType: 0,
    BlockedDestination: 0,
};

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

    static make<Alg extends Algorithm, CD extends ContentDigestAlgorithm | undefined = 'sha-256'>(options: {
        readonly algorithm: Alg;
        readonly label?: string | undefined;
        readonly components?: readonly SignatureComponent[] | undefined;
        readonly contentDigest?: CD;
        readonly tag?: string | undefined;
        readonly expires?: Duration.Input | undefined;
        readonly idHeader?: string | undefined;
    }): HttpSignature<Alg, CD>;
    static make(options: {
        readonly algorithm: Algorithm;
        readonly label?: string | undefined;
        readonly components?: readonly SignatureComponent[] | undefined;
        readonly contentDigest?: ContentDigestAlgorithm | undefined;
        readonly tag?: string | undefined;
        readonly expires?: Duration.Input | undefined;
        readonly idHeader?: string | undefined;
    }): HttpSignature {
        const expires = options.expires === undefined ? undefined : Duration.fromInputUnsafe(options.expires);
        if (expires !== undefined && (!Duration.isFinite(expires) || Duration.isLessThan(expires, Duration.zero))) {
            throw new Cause.IllegalArgumentError(`expires must be a finite non-negative duration, received ${Duration.format(expires)}`);
        }
        if (options.label !== undefined && !sfKeyPattern.test(options.label)) {
            throw new Cause.IllegalArgumentError(`label must be an RFC 8941 structured-field key, received "${options.label}"`);
        }
        const contentDigest = 'contentDigest' in options ? options.contentDigest : 'sha-256';
        const idHeader = options.idHeader === undefined ? undefined : String.toLowerCase(options.idHeader);
        const base = options.components ?? defaultComponents;
        const digestKeyIdentity = contentDigest === undefined ? undefined : componentIdentity(component('content-digest', { key: contentDigest }));
        const withDigest = contentDigest === undefined || base.some((entry) => componentIdentity(entry) === contentDigestIdentity || componentIdentity(entry) === digestKeyIdentity) ? base : [...base, 'content-digest'];
        const idIdentity = idHeader === undefined ? undefined : componentIdentity(idHeader);
        const components = idHeader === undefined || withDigest.some((entry) => componentIdentity(entry) === idIdentity) ? withDigest : [...withDigest, idHeader];
        return new HttpSignature({
            signatureHeader: 'signature',
            algorithm: options.algorithm,
            label: options.label,
            components,
            contentDigest,
            tag: options.tag,
            expires,
            idHeader,
        });
    }

    static readonly ed25519 = HttpSignature.make({ algorithm: 'ed25519' });
    static readonly ecdsaP256 = HttpSignature.make({ algorithm: 'ecdsa-p256-sha256' });
    static readonly ecdsaP384 = HttpSignature.make({ algorithm: 'ecdsa-p384-sha384' });
    static readonly rsaPssSha512 = HttpSignature.make({ algorithm: 'rsa-pss-sha512' });
    static readonly hmacSha256 = HttpSignature.make({ algorithm: 'hmac-sha256' });

    // --- [KEYS]

    loadKey(input: KeyInput<Alg>): Effect.Effect<LoadedKey<Alg, Alg extends 'hmac-sha256' ? CryptoError.CryptoError : CryptoError.CryptoError | Cause.IllegalArgumentError>, CryptoError.CryptoError, (Alg extends 'hmac-sha256' ? Mac.Mac : Signature.Signature) | ([CD] extends [undefined] ? never : Digest.Digest)>;
    loadKey(input: KeyInput<Algorithm>): Effect.Effect<LoadedKey<Algorithm, CryptoError.CryptoError | Cause.IllegalArgumentError>, CryptoError.CryptoError, Mac.Mac | Signature.Signature | Digest.Digest> {
        const isWrapped = (value: KeyInput<Algorithm>): value is { readonly keyid?: string | undefined; readonly key: KeyMaterial<Algorithm> } => !Redacted.isRedacted(value) && !Mac.isKey(value) && !Signature.isPrivateKey(value) && !Signature.isPublicKey(value) && Predicate.hasProperty(value, 'key');
        const keyid = isWrapped(input) ? input.keyid : undefined;
        const material = isWrapped(input) ? input.key : input;
        const resolveDigest: Effect.Effect<((body: Uint8Array) => Effect.Effect<Uint8Array>) | undefined, never, Digest.Digest> = this.contentDigest === undefined ? Effect.undefined : digestResolvers[this.contentDigest];
        const resolveHmacKey = (): Effect.Effect<Mac.Key, CryptoError.CryptoError> => {
            if (Mac.isKey(material)) {
                return material.algorithm.name === Mac.hmacSha256.name ? Effect.succeed(material) : new CryptoError.CryptoError({ module: 'Mac', method: 'key', reason: new CryptoError.InvalidKey({ description: `expected ${Mac.hmacSha256.name} key, received ${material.algorithm.name}` }) });
            }
            if (Signature.isPrivateKey(material) || Signature.isPublicKey(material)) {
                return new CryptoError.CryptoError({ module: 'Mac', method: 'key', reason: new CryptoError.InvalidKey({ description: `expected ${Mac.hmacSha256.name} key, received ${material.algorithm.name}` }) });
            }
            return Redacted.isRedacted(material) ? Mac.key(Mac.hmacSha256, encoder.encode(Redacted.value(material))) : KeyFormat.decodeSecret(KeyFormat.jwk, Mac.hmacSha256, material);
        };
        const resolveAsymmetricKey = (spec: Signature.Algorithm): Effect.Effect<Signature.PrivateKey | Signature.PublicKey, CryptoError.CryptoError> => {
            if (Signature.isPrivateKey(material) || Signature.isPublicKey(material)) {
                return material.algorithm.name === spec.name ? Effect.succeed(material) : new CryptoError.CryptoError({ module: 'Signature', method: 'key', reason: new CryptoError.InvalidKey({ description: `expected ${spec.name} key, received ${material.algorithm.name}` }) });
            }
            if (Mac.isKey(material)) {
                return new CryptoError.CryptoError({ module: 'Signature', method: 'key', reason: new CryptoError.InvalidKey({ description: `expected ${spec.name} key, received ${material.algorithm.name}` }) });
            }
            if (Redacted.isRedacted(material)) {
                const text = Redacted.value(material);
                const matched = pemDecoders.find(({ marker }) => text.includes(marker));
                return matched === undefined ? KeyFormat.decodePrivate(KeyFormat.pem(KeyFormat.pkcs8), spec, text) : matched.decode(spec, text);
            }
            return material.d === undefined ? KeyFormat.decodePublic(KeyFormat.jwk, spec, material) : KeyFormat.decodePrivate(KeyFormat.jwk, spec, material);
        };
        return Effect.gen({ self: this }, function* () {
            if (this.algorithm === 'hmac-sha256') {
                const [mac, key, digest] = yield* Effect.all([Mac.Mac, resolveHmacKey(), resolveDigest]);
                return {
                    keyid,
                    algorithm: this.algorithm,
                    canSign: true,
                    sign: (data: Uint8Array) => mac.sign(key, data),
                    verify: (signature: Uint8Array, data: Uint8Array) => mac.verify(key, signature, data),
                    digest,
                };
            }
            const [signer, key, digest] = yield* Effect.all([Signature.Signature, resolveAsymmetricKey(asymmetricSpecs[this.algorithm]), resolveDigest]);
            if (Signature.isPrivateKey(key)) {
                const publicKey = yield* signer.publicKeyOf(key);
                return {
                    keyid,
                    algorithm: this.algorithm,
                    canSign: true,
                    sign: (data: Uint8Array): Effect.Effect<Uint8Array, CryptoError.CryptoError | Cause.IllegalArgumentError> => signer.sign(key, data),
                    verify: (signature: Uint8Array, data: Uint8Array) => signer.verify(publicKey, signature, data),
                    digest,
                };
            }
            return {
                keyid,
                algorithm: this.algorithm,
                canSign: false,
                sign: (): Effect.Effect<Uint8Array, CryptoError.CryptoError | Cause.IllegalArgumentError> => new Cause.IllegalArgumentError('public key: verifies alone, sign with a shared secret or private key'),
                verify: (signature: Uint8Array, data: Uint8Array) => signer.verify(key, signature, data),
                digest,
            };
        });
    }

    // --- [PROTOCOL]

    signMessage(
        keys: Array.NonEmptyReadonlyArray<{
            readonly keyid: string | undefined;
            readonly algorithm: Alg;
            readonly sign: (data: Uint8Array) => Effect.Effect<Uint8Array, Alg extends 'hmac-sha256' ? CryptoError.CryptoError : CryptoError.CryptoError | Cause.IllegalArgumentError>;
            readonly digest: ((body: Uint8Array) => Effect.Effect<Uint8Array>) | undefined;
        }>,
        input: SignInput,
    ): Effect.Effect<Headers.Headers, CryptoError.CryptoError | Cause.IllegalArgumentError> {
        const created = DateTime.toEpochSeconds(input.now);
        const expires = this.expires === undefined ? undefined : created + Math.floor(Duration.toSeconds(this.expires));
        const baseLabel = this.label ?? 'sig1';
        const { components, tag, idHeader } = this;
        const signKey = (descriptor: RequestDescriptor) => (key: (typeof keys)[number], index: number) =>
            runAsync<SignatureFields, CryptoError.CryptoError | Cause.IllegalArgumentError, Cause.IllegalArgumentError>(
                (run) =>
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
                (cause) => (isSignatureError(cause) ? Option.some(new Cause.IllegalArgumentError(cause.message)) : Option.none()),
            );
        return Effect.gen({ self: this }, function* () {
            const digestFn = keys.find((key) => key.digest !== undefined)?.digest;
            if (this.contentDigest !== undefined && digestFn === undefined) {
                return yield* new Cause.IllegalArgumentError('content-digest: key was not loaded with a digest service');
            }
            const digestHeader = this.contentDigest === undefined || digestFn === undefined ? Option.none<string>() : Option.some(serializeDictionary(new Map([[this.contentDigest, [yield* digestFn(input.body), new Map()]]])));
            const withId = this.idHeader === undefined ? input.headers : Headers.set(input.headers, this.idHeader, input.id);
            const headers = Option.match(digestHeader, { onNone: () => withId, onSome: (value) => Headers.set(withId, 'content-digest', value) });
            const signedFields = yield* Effect.forEach(keys, signKey(toDescriptor(input.method, input.url, headers)));
            return Headers.fromInput([
                ...(this.idHeader === undefined ? [] : ([[this.idHeader, input.id]] as const)),
                ...Option.toArray(Option.map(digestHeader, (value) => ['content-digest', value] as const)),
                ['signature', signedFields.map(Struct.get('signature')).join(', ')],
                ['signature-input', signedFields.map(Struct.get('signatureInput')).join(', ')],
            ]);
        });
    }

    verifyMessage(keys: Array.NonEmptyReadonlyArray<VerifyKey>, input: VerifyInput): Effect.Effect<{ readonly id: Option.Option<string> }, CryptoError.CryptoError | WebhookError> {
        const finiteTolerance = Duration.isFinite(input.tolerance);
        const toleranceSeconds = finiteTolerance ? Math.max(0, Math.floor(Duration.toSeconds(input.tolerance))) : infinityClockSkew;
        const descriptor = toDescriptor(input.method, input.url, input.headers);
        const { algorithm, components, tag } = this;
        const matchKey = (active: readonly VerifyKey[], data: Uint8Array, signature: Uint8Array) =>
            Effect.map(
                Effect.findFirst(active, (key) => key.verify(signature, data)),
                Option.isSome,
            );
        const verifyLabel = (label: string, inputMember: Item | InnerList | undefined): Effect.Effect<VerifiedSignature, CryptoError.CryptoError | WebhookError> =>
            runAsync<VerifiedSignature, CryptoError.CryptoError, SignatureError>(
                (run) =>
                    verifySignature(descriptor, {
                        label,
                        policy: {
                            algorithms: [algorithm],
                            requiredComponents: components,
                            requiredParameters: ['created'],
                            now: DateTime.toEpochSeconds(input.now),
                            ...(finiteTolerance ? { maxAge: 0, clockSkew: toleranceSeconds } : { clockSkew: infinityClockSkew }),
                            ...(tag === undefined ? {} : { validate: ({ parameters }) => parameters.tag === tag }),
                        },
                        resolveVerifier: (candidate) => {
                            const { keyid } = candidate.parameters;
                            const matching = keyid === undefined ? keys : keys.filter((key) => key.keyid === keyid);
                            const active = keyid === undefined || matching.length > 0 ? matching : keys.filter((key) => key.keyid === undefined);
                            return {
                                algorithm,
                                verify: (data, signature) => run(matchKey(active, data, signature)),
                            };
                        },
                    }),
                (cause) => (isSignatureError(cause) ? Option.some(cause) : Option.none()),
            ).pipe(Effect.catchIf(isSignatureError, (error) => classifySignatureError(error, inputMember, components, input.now, finiteTolerance ? toleranceSeconds : undefined)));
        return Effect.gen({ self: this }, function* () {
            yield* Effect.fromOption(Headers.get(input.headers, 'signature'), WebhookError.of({ _tag: 'Unsigned' }, 'signature'));
            const rawInput = yield* Effect.fromOption(Headers.get(input.headers, 'signature-input'), WebhookError.of({ _tag: 'Unsigned' }, 'signature'));
            const inputDictionary = yield* Effect.try({
                try: () => parseDictionary(rawInput),
                catch: WebhookError.of({ _tag: 'Unsigned' }, 'signature'),
            });
            const configuredLabel = this.label;
            const matchedLabels = configuredLabel === undefined ? [...inputDictionary.keys()] : [...inputDictionary.keys()].filter((entry) => entry === configuredLabel || (entry.startsWith(`${configuredLabel}_`) && /^[1-9]\d*$/u.test(entry.slice(configuredLabel.length + 1))));
            const candidateLabels = configuredLabel !== undefined && matchedLabels.length === 0 ? [configuredLabel] : matchedLabels;
            if (!Array.isReadonlyArrayNonEmpty(candidateLabels)) {
                return yield* WebhookError.of({ _tag: 'Unsigned' }, 'signature')();
            }
            const verified = yield* verifyLabels(candidateLabels, (label) => verifyLabel(label, inputDictionary.get(label)), undefined);
            if (this.contentDigest !== undefined) {
                const digestFn = keys.find((key) => key.digest !== undefined)?.digest;
                if (digestFn === undefined) {
                    return yield* WebhookError.of({ _tag: 'Mismatch' }, 'content-digest')();
                }
                const rawDigest = yield* Effect.fromOption(Headers.get(input.headers, 'content-digest'), WebhookError.of({ _tag: 'Unsigned' }, 'content-digest'));
                const digestDictionary = yield* Effect.try({
                    try: () => parseDictionary(rawDigest),
                    catch: WebhookError.of({ _tag: 'Unsigned' }, 'content-digest'),
                });
                const digestEntry = digestDictionary.get(this.contentDigest);
                if (digestEntry === undefined || isInnerList(digestEntry) || !(digestEntry[0] instanceof ArrayBuffer)) {
                    return yield* WebhookError.of({ _tag: 'Unsigned' }, 'content-digest')();
                }
                const expected = yield* digestFn(input.body);
                if (!Mac.timingSafeEqual(expected, new Uint8Array(digestEntry[0]))) {
                    return yield* WebhookError.of({ _tag: 'Mismatch' }, 'content-digest')();
                }
            }
            const id = this.idHeader === undefined ? Option.fromUndefinedOr(verified.parameters.nonce) : Headers.get(input.headers, this.idHeader);
            return { id };
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const toDescriptor = (method: string, url: string, headers: Headers.Headers): RequestDescriptor => ({
    kind: 'request',
    method: String.toUpperCase(method),
    targetUri: url,
    fields: Object.entries(headers).map(([name, value]) => ({ name, value })),
});

const runAsync = <A, EEffect, ECatch>(operation: (run: <B>(effect: Effect.Effect<B, EEffect>) => Promise<B>) => Promise<A>, mapError: (cause: unknown) => Option.Option<ECatch>): Effect.Effect<A, EEffect | ECatch> =>
    Effect.gen(function* () {
        const runExit = Effect.runPromiseExitWith(yield* Effect.context<never>());
        const failedCauses = new WeakMap<Cause.UnknownError, Cause.Cause<EEffect>>();
        const unwrap = <B>(exit: Exit.Exit<B, EEffect>): Promise<B> => {
            if (Exit.isSuccess(exit)) {
                return Promise.resolve(exit.value);
            }
            const token = new Cause.UnknownError(exit.cause);
            failedCauses.set(token, exit.cause);
            return Promise.reject(token);
        };
        return yield* Effect.tryPromise({
            try: (signal) => operation((effect) => runExit(effect, { signal }).then(unwrap)),
            catch: (cause) => (Cause.isUnknownError(cause) && failedCauses.has(cause) ? cause : Option.getOrElse(mapError(cause), () => new Cause.UnknownError(cause))),
        }).pipe(
            Effect.catchIf(Cause.isUnknownError, (error) => {
                const cause = failedCauses.get(error);
                return cause === undefined ? Effect.die(error.cause) : Effect.failCause(cause);
            }),
        );
    });

const verifyLabels = ([label, ...rest]: Array.NonEmptyReadonlyArray<string>, attempt: (label: string) => Effect.Effect<VerifiedSignature, CryptoError.CryptoError | WebhookError>, bestError: WebhookError | undefined): Effect.Effect<VerifiedSignature, CryptoError.CryptoError | WebhookError> =>
    Effect.catchTag(attempt(label), 'WebhookError', (error) => {
        const best = bestError === undefined || failureRanks[error.reason._tag] > failureRanks[bestError.reason._tag] ? error : bestError;
        return Array.isReadonlyArrayNonEmpty(rest) ? verifyLabels(rest, attempt, best) : best;
    });

const classifySignatureError = (error: SignatureError, inputMember: Item | InnerList | undefined, requiredComponents: readonly SignatureComponent[], now: DateTime.Utc, toleranceSeconds: number | undefined): WebhookError =>
    Match.value(error.code).pipe(
        Match.whenOr('MissingField', 'MalformedField', 'LabelRequired', 'LabelMismatch', 'DuplicateLabel', 'InvalidComponent', 'DuplicateComponent', 'UnsupportedFeature', () => WebhookError.of({ _tag: 'Unsigned' }, 'signature')(error)),
        Match.when('PolicyViolation', () => {
            if (inputMember === undefined || !isInnerList(inputMember)) {
                return WebhookError.of({ _tag: 'Unsigned' }, 'signature')(error);
            }
            const present = new Set(Array.filterMap(inputMember[0], ([name, params]) => (Predicate.isString(name) ? Result.succeed(serializeItem(name, new Map([...params].toSorted(([left], [right]) => Order.String(left, right))))) : Result.failVoid)));
            const missingRequired = requiredComponents.some((required) => {
                const identity = Predicate.isString(required)
                    ? componentIdentity(required)
                    : componentIdentity(
                          component(
                              required.name,
                              Object.fromEntries(
                                  Record.toEntries(required.parameters)
                                      .filter(([, value]) => value !== undefined)
                                      .toSorted(([left], [right]) => Order.String(left, right)),
                              ),
                          ),
                      );
                return !present.has(identity);
            });
            if (missingRequired) {
                return WebhookError.of({ _tag: 'Unsigned' }, 'signature')(error);
            }
            const parameters: ReadonlyMap<string, unknown> = inputMember[1];
            const created = parameters.get('created');
            if (!Predicate.isNumber(created)) {
                return WebhookError.of({ _tag: 'Unsigned' }, 'signature')(error);
            }
            if (toleranceSeconds !== undefined) {
                const nowSeconds = DateTime.toEpochSeconds(now);
                if (created > nowSeconds + toleranceSeconds) {
                    return WebhookError.of({ _tag: 'Stale', skew: Duration.abs(DateTime.distance(now, DateTime.fromEpochSeconds(created))) }, 'signature')(error);
                }
                const expires = parameters.get('expires');
                if (Predicate.isNumber(expires) && expires < nowSeconds - toleranceSeconds) {
                    return WebhookError.of({ _tag: 'Stale', skew: Duration.abs(DateTime.distance(now, DateTime.fromEpochSeconds(expires))) }, 'signature')(error);
                }
                if (nowSeconds - created > toleranceSeconds) {
                    return WebhookError.of({ _tag: 'Stale', skew: Duration.abs(DateTime.distance(now, DateTime.fromEpochSeconds(created))) }, 'signature')(error);
                }
            }
            return WebhookError.of({ _tag: 'Mismatch' }, 'signature')(error);
        }),
        Match.whenOr('AlgorithmMismatch', 'VerificationFailed', 'ResolverFailed', () => WebhookError.of({ _tag: 'Mismatch' }, 'signature')(error)),
        Match.exhaustive,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { HttpSignature };
