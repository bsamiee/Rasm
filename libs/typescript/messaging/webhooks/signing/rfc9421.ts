import { Array, Cause, Data, DateTime, Duration, Effect, Exit, Match, Option, Predicate, Record, Redacted, Result, String } from 'effect';
import { CryptoError, Digest, KeyFormat, Mac, Signature } from 'effect/crypto';
import { Headers } from 'effect/http';
import { appendSignature, component, componentIdentity, createSignature, isSignatureError, type RequestDescriptor, type SignatureComponent, type SignatureError, type SignatureFields, type SignatureParameters, type VerifiedSignature, verifySignature } from 'http-message-sig';
import { type InnerList, isInnerList, type Item, parseDictionary, serializeDictionary, serializeItem } from 'structured-headers';
import { WebhookError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type AsymmetricAlgorithm = 'ed25519' | 'ecdsa-p256-sha256' | 'ecdsa-p384-sha384' | 'rsa-pss-sha512';
type Algorithm = AsymmetricAlgorithm | 'hmac-sha256';
type ContentDigestAlgorithm = 'sha-256' | 'sha-512';
type KeyEntry<M> = M | { readonly keyid?: string | undefined; readonly key: M };

interface VerifyKey {
    readonly keyid: string | undefined;
    readonly verify: (signature: Uint8Array, data: Uint8Array) => Effect.Effect<boolean, CryptoError.CryptoError>;
    readonly digest: ((body: Uint8Array) => Effect.Effect<Uint8Array>) | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const emptyBytes = new Uint8Array(0);
const infinityClockSkew = 1e12;
const defaultComponents: readonly SignatureComponent[] = ['@method', '@target-uri'];
const contentDigestIdentity = componentIdentity('content-digest');
const publicKeySignError = new Cause.IllegalArgumentError('public key: verifies alone, sign with a shared secret or private key');
const pemDecoders = [
    { marker: '-----BEGIN PRIVATE KEY-----', format: KeyFormat.pem(KeyFormat.pkcs8), role: 'private' },
    { marker: '-----BEGIN RSA PRIVATE KEY-----', format: KeyFormat.pem(KeyFormat.pkcs1), role: 'private' },
    { marker: '-----BEGIN EC PRIVATE KEY-----', format: KeyFormat.pem(KeyFormat.sec1), role: 'private' },
    { marker: '-----BEGIN PUBLIC KEY-----', format: KeyFormat.pem(KeyFormat.spki), role: 'public' },
] as const;
const noDigest: Effect.Effect<((body: Uint8Array) => Effect.Effect<Uint8Array>) | undefined> = Effect.undefined;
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

class HmacLoader extends Data.Class<{ readonly algorithm: 'hmac-sha256' }> {
    load(input: KeyEntry<Redacted.Redacted<string> | Mac.Key | KeyFormat.JsonWebKey>) {
        return Effect.gen({ self: this }, function* () {
            const { keyid, key: material } = unwrapKey(input);
            const [mac, key] = yield* Effect.all([Mac.Mac, decodeHmacKey(material)]);
            return {
                keyid,
                algorithm: this.algorithm,
                canSign: true,
                sign: (data: Uint8Array) => mac.sign(key, data),
                verify: (signature: Uint8Array, data: Uint8Array) => mac.verify(key, signature, data),
            };
        });
    }
}

class AsymmetricLoader<Alg extends AsymmetricAlgorithm, Spec extends Signature.Algorithm> extends Data.Class<{
    readonly algorithm: Alg;
    readonly spec: Spec;
}> {
    load(input: KeyEntry<Redacted.Redacted<string> | Signature.PrivateKey<Spec> | Signature.PublicKey<Spec> | KeyFormat.JsonWebKey>) {
        return Effect.gen({ self: this }, function* () {
            const { keyid, key: material } = unwrapKey(input);
            const [signer, key] = yield* Effect.all([Signature.Signature, decodeAsymmetricKey(this.spec, material)]);
            if (Signature.isPrivateKey(key)) {
                const publicKey = yield* signer.publicKeyOf(key);
                return {
                    keyid,
                    algorithm: this.algorithm,
                    canSign: true,
                    sign: (data: Uint8Array): Effect.Effect<Uint8Array, CryptoError.CryptoError | Cause.IllegalArgumentError> => signer.sign(key, data),
                    verify: (signature: Uint8Array, data: Uint8Array) => signer.verify(publicKey, signature, data),
                };
            }
            return {
                keyid,
                algorithm: this.algorithm,
                canSign: false,
                sign: (): Effect.Effect<Uint8Array, CryptoError.CryptoError | Cause.IllegalArgumentError> => publicKeySignError,
                verify: (signature: Uint8Array, data: Uint8Array) => signer.verify(key, signature, data),
            };
        });
    }
}

const algorithmLoaders = {
    'hmac-sha256': new HmacLoader({ algorithm: 'hmac-sha256' }),
    ed25519: new AsymmetricLoader({ algorithm: 'ed25519', spec: Signature.ed25519 }),
    'ecdsa-p256-sha256': new AsymmetricLoader({ algorithm: 'ecdsa-p256-sha256', spec: Signature.ecdsaP256 }),
    'ecdsa-p384-sha384': new AsymmetricLoader({ algorithm: 'ecdsa-p384-sha384', spec: Signature.ecdsaP384 }),
    'rsa-pss-sha512': new AsymmetricLoader({ algorithm: 'rsa-pss-sha512', spec: Signature.rsaPssSha512 }),
} as const;

class HttpSignature<
    out Alg extends 'ed25519' | 'ecdsa-p256-sha256' | 'ecdsa-p384-sha384' | 'rsa-pss-sha512' | 'hmac-sha256' = 'ed25519' | 'ecdsa-p256-sha256' | 'ecdsa-p384-sha384' | 'rsa-pss-sha512' | 'hmac-sha256',
    out ESign = CryptoError.CryptoError | Cause.IllegalArgumentError,
    out R = Mac.Mac | Signature.Signature | Digest.Digest,
    in K = Redacted.Redacted<string> | KeyFormat.JsonWebKey | { readonly keyid?: string | undefined; readonly key: Redacted.Redacted<string> | KeyFormat.JsonWebKey },
> extends Data.Class<{
    readonly signatureHeader: 'signature';
    readonly algorithm: Alg;
    readonly label: string | undefined;
    readonly components: readonly SignatureComponent[];
    readonly contentDigest: 'sha-256' | 'sha-512' | undefined;
    readonly tag: string | undefined;
    readonly expires: Duration.Duration | undefined;
    readonly idHeader: string | undefined;
    readonly loader: {
        readonly load: (input: K) => Effect.Effect<
            {
                readonly keyid: string | undefined;
                readonly algorithm: Alg;
                readonly canSign: boolean;
                readonly sign: (data: Uint8Array) => Effect.Effect<Uint8Array, ESign>;
                readonly verify: (signature: Uint8Array, data: Uint8Array) => Effect.Effect<boolean, CryptoError.CryptoError>;
            },
            CryptoError.CryptoError,
            R
        >;
    };
    readonly digest: Effect.Effect<((body: Uint8Array) => Effect.Effect<Uint8Array>) | undefined, never, R>;
}> {
    // --- [CONSTRUCTORS]

    static make<Alg extends 'ed25519' | 'ecdsa-p256-sha256' | 'ecdsa-p384-sha384' | 'rsa-pss-sha512' | 'hmac-sha256'>(options: {
        readonly algorithm: Alg;
        readonly label?: string | undefined;
        readonly components?: readonly SignatureComponent[] | undefined;
        readonly contentDigest: undefined;
        readonly tag?: string | undefined;
        readonly expires?: Duration.Input | undefined;
        readonly idHeader?: string | undefined;
    }): HttpSignature<
        Alg,
        Alg extends 'hmac-sha256' ? CryptoError.CryptoError : CryptoError.CryptoError | Cause.IllegalArgumentError,
        Alg extends 'hmac-sha256' ? Mac.Mac : Signature.Signature,
        | Redacted.Redacted<string>
        | KeyFormat.JsonWebKey
        | {
              readonly 'hmac-sha256': Mac.Key;
              readonly ed25519: Signature.PrivateKey<Signature.Ed25519> | Signature.PublicKey<Signature.Ed25519>;
              readonly 'ecdsa-p256-sha256': Signature.PrivateKey<Signature.Ecdsa<'P-256'>> | Signature.PublicKey<Signature.Ecdsa<'P-256'>>;
              readonly 'ecdsa-p384-sha384': Signature.PrivateKey<Signature.Ecdsa<'P-384'>> | Signature.PublicKey<Signature.Ecdsa<'P-384'>>;
              readonly 'rsa-pss-sha512': Signature.PrivateKey<Signature.RsaPss> | Signature.PublicKey<Signature.RsaPss>;
          }[Alg]
        | {
              readonly keyid?: string | undefined;
              readonly key:
                  | Redacted.Redacted<string>
                  | KeyFormat.JsonWebKey
                  | {
                        readonly 'hmac-sha256': Mac.Key;
                        readonly ed25519: Signature.PrivateKey<Signature.Ed25519> | Signature.PublicKey<Signature.Ed25519>;
                        readonly 'ecdsa-p256-sha256': Signature.PrivateKey<Signature.Ecdsa<'P-256'>> | Signature.PublicKey<Signature.Ecdsa<'P-256'>>;
                        readonly 'ecdsa-p384-sha384': Signature.PrivateKey<Signature.Ecdsa<'P-384'>> | Signature.PublicKey<Signature.Ecdsa<'P-384'>>;
                        readonly 'rsa-pss-sha512': Signature.PrivateKey<Signature.RsaPss> | Signature.PublicKey<Signature.RsaPss>;
                    }[Alg];
          }
    >;
    static make<Alg extends 'ed25519' | 'ecdsa-p256-sha256' | 'ecdsa-p384-sha384' | 'rsa-pss-sha512' | 'hmac-sha256'>(options: {
        readonly algorithm: Alg;
        readonly label?: string | undefined;
        readonly components?: readonly SignatureComponent[] | undefined;
        readonly contentDigest?: 'sha-256' | 'sha-512' | undefined;
        readonly tag?: string | undefined;
        readonly expires?: Duration.Input | undefined;
        readonly idHeader?: string | undefined;
    }): HttpSignature<
        Alg,
        Alg extends 'hmac-sha256' ? CryptoError.CryptoError : CryptoError.CryptoError | Cause.IllegalArgumentError,
        (Alg extends 'hmac-sha256' ? Mac.Mac : Signature.Signature) | Digest.Digest,
        | Redacted.Redacted<string>
        | KeyFormat.JsonWebKey
        | {
              readonly 'hmac-sha256': Mac.Key;
              readonly ed25519: Signature.PrivateKey<Signature.Ed25519> | Signature.PublicKey<Signature.Ed25519>;
              readonly 'ecdsa-p256-sha256': Signature.PrivateKey<Signature.Ecdsa<'P-256'>> | Signature.PublicKey<Signature.Ecdsa<'P-256'>>;
              readonly 'ecdsa-p384-sha384': Signature.PrivateKey<Signature.Ecdsa<'P-384'>> | Signature.PublicKey<Signature.Ecdsa<'P-384'>>;
              readonly 'rsa-pss-sha512': Signature.PrivateKey<Signature.RsaPss> | Signature.PublicKey<Signature.RsaPss>;
          }[Alg]
        | {
              readonly keyid?: string | undefined;
              readonly key:
                  | Redacted.Redacted<string>
                  | KeyFormat.JsonWebKey
                  | {
                        readonly 'hmac-sha256': Mac.Key;
                        readonly ed25519: Signature.PrivateKey<Signature.Ed25519> | Signature.PublicKey<Signature.Ed25519>;
                        readonly 'ecdsa-p256-sha256': Signature.PrivateKey<Signature.Ecdsa<'P-256'>> | Signature.PublicKey<Signature.Ecdsa<'P-256'>>;
                        readonly 'ecdsa-p384-sha384': Signature.PrivateKey<Signature.Ecdsa<'P-384'>> | Signature.PublicKey<Signature.Ecdsa<'P-384'>>;
                        readonly 'rsa-pss-sha512': Signature.PrivateKey<Signature.RsaPss> | Signature.PublicKey<Signature.RsaPss>;
                    }[Alg];
          }
    >;
    static make(options: {
        readonly algorithm: 'ed25519' | 'ecdsa-p256-sha256' | 'ecdsa-p384-sha384' | 'rsa-pss-sha512' | 'hmac-sha256';
        readonly label?: string | undefined;
        readonly components?: readonly SignatureComponent[] | undefined;
        readonly contentDigest?: 'sha-256' | 'sha-512' | undefined;
        readonly tag?: string | undefined;
        readonly expires?: Duration.Input | undefined;
        readonly idHeader?: string | undefined;
    }): HttpSignature {
        const expires = options.expires === undefined ? undefined : Duration.fromInputUnsafe(options.expires);
        if (expires !== undefined && (!Duration.isFinite(expires) || Duration.isLessThan(expires, Duration.zero))) {
            throw new Cause.IllegalArgumentError(`expires must be a finite non-negative duration, received ${Duration.format(expires)}`);
        }
        const contentDigest = 'contentDigest' in options ? options.contentDigest : 'sha-256';
        const idHeader = options.idHeader === undefined ? undefined : String.toLowerCase(options.idHeader);
        const base = options.components ?? defaultComponents;
        const digestKeyIdentity = contentDigest === undefined ? undefined : componentIdentity(component('content-digest', { key: contentDigest }));
        const withDigest = contentDigest === undefined || base.some((entry) => componentIdentity(entry) === contentDigestIdentity || componentIdentity(entry) === digestKeyIdentity) ? base : [...base, 'content-digest'];
        const idIdentity = idHeader === undefined ? undefined : componentIdentity(idHeader);
        const components = idHeader === undefined || withDigest.some((entry) => componentIdentity(entry) === idIdentity) ? withDigest : [...withDigest, idHeader];
        const digest = contentDigest === undefined ? noDigest : digestResolvers[contentDigest];
        const fields = {
            label: options.label,
            components,
            contentDigest,
            tag: options.tag,
            expires,
            idHeader,
            digest,
        };
        const build = <A extends 'ed25519' | 'ecdsa-p256-sha256' | 'ecdsa-p384-sha384' | 'rsa-pss-sha512' | 'hmac-sha256', E, S, M>(
            algorithm: A,
            loader: {
                readonly load: (input: M) => Effect.Effect<
                    {
                        readonly keyid: string | undefined;
                        readonly algorithm: A;
                        readonly canSign: boolean;
                        readonly sign: (data: Uint8Array) => Effect.Effect<Uint8Array, E>;
                        readonly verify: (signature: Uint8Array, data: Uint8Array) => Effect.Effect<boolean, CryptoError.CryptoError>;
                    },
                    CryptoError.CryptoError,
                    S
                >;
            },
        ) => new HttpSignature<A, E, S | Digest.Digest, M>({ signatureHeader: 'signature', algorithm, loader, ...fields });
        return Match.value(options.algorithm).pipe(
            Match.when('hmac-sha256', () => build('hmac-sha256', algorithmLoaders['hmac-sha256'])),
            Match.when('ed25519', () => build('ed25519', algorithmLoaders.ed25519)),
            Match.when('ecdsa-p256-sha256', () => build('ecdsa-p256-sha256', algorithmLoaders['ecdsa-p256-sha256'])),
            Match.when('ecdsa-p384-sha384', () => build('ecdsa-p384-sha384', algorithmLoaders['ecdsa-p384-sha384'])),
            Match.when('rsa-pss-sha512', () => build('rsa-pss-sha512', algorithmLoaders['rsa-pss-sha512'])),
            Match.exhaustive,
        );
    }

    static readonly ed25519 = HttpSignature.make({ algorithm: 'ed25519' });
    static readonly ecdsaP256 = HttpSignature.make({ algorithm: 'ecdsa-p256-sha256' });
    static readonly ecdsaP384 = HttpSignature.make({ algorithm: 'ecdsa-p384-sha384' });
    static readonly rsaPssSha512 = HttpSignature.make({ algorithm: 'rsa-pss-sha512' });
    static readonly hmacSha256 = HttpSignature.make({ algorithm: 'hmac-sha256' });

    // --- [KEYS]

    loadKey(input: K): Effect.Effect<
        {
            readonly keyid: string | undefined;
            readonly algorithm: Alg;
            readonly canSign: boolean;
            readonly sign: (data: Uint8Array) => Effect.Effect<Uint8Array, ESign>;
            readonly verify: (signature: Uint8Array, data: Uint8Array) => Effect.Effect<boolean, CryptoError.CryptoError>;
            readonly digest: ((body: Uint8Array) => Effect.Effect<Uint8Array>) | undefined;
        },
        CryptoError.CryptoError,
        R
    > {
        return Effect.all([this.loader.load(input), this.digest]).pipe(Effect.map(([loaded, digest]) => ({ ...loaded, digest })));
    }

    // --- [PROTOCOL]

    signMessage(
        keys: Array.NonEmptyReadonlyArray<{
            readonly keyid: string | undefined;
            readonly algorithm: Alg;
            readonly sign: (data: Uint8Array) => Effect.Effect<Uint8Array, ESign>;
            readonly digest: ((body: Uint8Array) => Effect.Effect<Uint8Array>) | undefined;
        }>,
        input: {
            readonly id: string;
            readonly method: string;
            readonly url: string;
            readonly headers: Headers.Headers;
            readonly body: Uint8Array;
            readonly now: DateTime.Utc;
        },
    ): Effect.Effect<Headers.Headers, ESign | Cause.IllegalArgumentError> {
        return Effect.gen({ self: this }, function* () {
            const runExit = Effect.runPromiseExitWith(yield* Effect.context<never>());
            const created = DateTime.toEpochSeconds(input.now);
            const expires = this.expires === undefined ? undefined : created + Math.floor(Duration.toSeconds(this.expires));
            const digestHeader = yield* computeContentDigest(this.contentDigest, Array.headNonEmpty(keys).digest, input.body);
            const withId = this.idHeader === undefined ? input.headers : Headers.set(input.headers, this.idHeader, input.id);
            const headers = Option.match(digestHeader, { onNone: () => withId, onSome: (value) => Headers.set(withId, 'content-digest', value) });
            const descriptor = toDescriptor(input.method, input.url, headers);
            const baseLabel = this.label ?? 'sig1';
            const signedFields = yield* Effect.forEach(keys, (key, index) =>
                signWithKey(
                    descriptor,
                    {
                        label: keys.length === 1 ? baseLabel : `${baseLabel}_${index + 1}`,
                        components: this.components,
                        parameters: {
                            created,
                            ...(expires === undefined ? {} : { expires }),
                            alg: key.algorithm,
                            ...(key.keyid === undefined ? {} : { keyid: key.keyid }),
                            ...(this.tag === undefined ? {} : { tag: this.tag }),
                            ...(this.idHeader === undefined ? { nonce: input.id } : {}),
                        },
                        algorithm: key.algorithm,
                        sign: key.sign,
                    },
                    runExit,
                ),
            );
            const collected = Array.reduce(signedFields, new globalThis.Headers(), appendSignature);
            return Headers.fromInput([
                ...(this.idHeader === undefined ? [] : ([[this.idHeader, input.id]] as const)),
                ...Option.toArray(Option.map(digestHeader, (value) => ['content-digest', value] as const)),
                ...Option.toArray(Option.map(Option.fromNullishOr(collected.get('signature')), (value) => ['signature', value] as const)),
                ...Option.toArray(Option.map(Option.fromNullishOr(collected.get('signature-input')), (value) => ['signature-input', value] as const)),
            ]);
        });
    }

    verifyMessage(
        keys: Array.NonEmptyReadonlyArray<{
            readonly keyid: string | undefined;
            readonly verify: (signature: Uint8Array, data: Uint8Array) => Effect.Effect<boolean, CryptoError.CryptoError>;
            readonly digest: ((body: Uint8Array) => Effect.Effect<Uint8Array>) | undefined;
        }>,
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
            yield* Effect.fromOption(Headers.get(input.headers, 'signature'), WebhookError.of({ _tag: 'Unsigned' }, 'signature'));
            const rawInput = yield* Effect.fromOption(Headers.get(input.headers, 'signature-input'), WebhookError.of({ _tag: 'Unsigned' }, 'signature'));
            const inputDictionary = yield* Effect.try({
                try: () => parseDictionary(rawInput),
                catch: WebhookError.of({ _tag: 'Unsigned' }, 'signature'),
            });
            const labels = yield* selectLabels(this.label, inputDictionary);
            const runExit = Effect.runPromiseExitWith(yield* Effect.context<never>());
            const descriptor = toDescriptor(input.method, input.url, input.headers);
            const outcome = yield* Effect.forEach(labels, (label) => Effect.flip(verifyWithLabel(descriptor, label, inputDictionary.get(label), this, keys, input, runExit))).pipe(Effect.flip, Effect.mapError(selectWebhookError));
            const { verified, matchedKey } = yield* Effect.fromResult(outcome);
            if (this.contentDigest !== undefined) {
                yield* verifyContentDigest(this.contentDigest, matchedKey.digest, input.headers, input.body);
            }
            const id = this.idHeader === undefined ? Option.fromUndefinedOr(verified.parameters.nonce) : Headers.get(input.headers, this.idHeader);
            return { id };
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isWrappedKey = <M>(input: KeyEntry<M>): input is { readonly keyid?: string | undefined; readonly key: M } => Predicate.isObject(input) && Predicate.hasProperty(input, 'key') && !Redacted.isRedacted(input) && !Mac.isKey(input) && !Signature.isPrivateKey(input) && !Signature.isPublicKey(input);

const unwrapKey = <M>(input: KeyEntry<M>): { readonly keyid: string | undefined; readonly key: M } => (isWrappedKey(input) ? { keyid: input.keyid, key: input.key } : { keyid: undefined, key: input });

const decodeHmacKey = (material: Redacted.Redacted<string> | Mac.Key | KeyFormat.JsonWebKey): Effect.Effect<Mac.Key, CryptoError.CryptoError> => {
    if (Mac.isKey(material)) {
        return material.algorithm.name === Mac.hmacSha256.name ? Effect.succeed(material) : new CryptoError.CryptoError({ module: 'Mac', method: 'key', reason: new CryptoError.InvalidKey({ description: `expected ${Mac.hmacSha256.name} key, received ${material.algorithm.name}` }) });
    }
    return Redacted.isRedacted(material) ? Mac.key(Mac.hmacSha256, encoder.encode(Redacted.value(material))) : KeyFormat.decodeSecret(KeyFormat.jwk, Mac.hmacSha256, material);
};

const decodeAsymmetricKey = <Spec extends Signature.Algorithm>(spec: Spec, material: Redacted.Redacted<string> | Signature.PrivateKey<Spec> | Signature.PublicKey<Spec> | KeyFormat.JsonWebKey): Effect.Effect<Signature.PrivateKey | Signature.PublicKey, CryptoError.CryptoError> => {
    if (Signature.isPrivateKey(material) || Signature.isPublicKey(material)) {
        return material.algorithm.name === spec.name ? Effect.succeed(material) : new CryptoError.CryptoError({ module: 'Signature', method: 'key', reason: new CryptoError.InvalidKey({ description: `expected ${spec.name} key, received ${material.algorithm.name}` }) });
    }
    if (Redacted.isRedacted(material)) {
        const text = Redacted.value(material);
        const matched = pemDecoders.find(({ marker }) => text.includes(marker));
        if (matched === undefined) {
            return KeyFormat.decodePrivate(KeyFormat.pem(KeyFormat.pkcs8), spec, text);
        }
        return matched.role === 'private' ? KeyFormat.decodePrivate(matched.format, spec, text) : KeyFormat.decodePublic(matched.format, spec, text);
    }
    return material.d === undefined ? KeyFormat.decodePublic(KeyFormat.jwk, spec, material) : KeyFormat.decodePrivate(KeyFormat.jwk, spec, material);
};

const computeContentDigest = (algorithm: ContentDigestAlgorithm | undefined, digestFn: ((body: Uint8Array) => Effect.Effect<Uint8Array>) | undefined, body: Uint8Array): Effect.Effect<Option.Option<string>, Cause.IllegalArgumentError> => {
    if (algorithm === undefined) {
        return Effect.succeedNone;
    }
    if (digestFn === undefined) {
        return new Cause.IllegalArgumentError('content-digest: key was not loaded with a digest service');
    }
    return Effect.map(digestFn(body), (hash) => Option.some(serializeDictionary(new Map([[algorithm, [hash, new Map()]]]))));
};

const toDescriptor = (method: string, url: string, headers: Headers.Headers): RequestDescriptor => ({
    kind: 'request',
    method: String.toUpperCase(method),
    targetUri: url,
    fields: Object.entries(headers).map(([name, value]) => ({ name, value })),
});

const signWithKey = <ESign>(
    descriptor: RequestDescriptor,
    options: {
        readonly label: string;
        readonly components: readonly SignatureComponent[];
        readonly parameters: SignatureParameters;
        readonly algorithm: Algorithm;
        readonly sign: (data: Uint8Array) => Effect.Effect<Uint8Array, ESign>;
    },
    runExit: <A, E>(effect: Effect.Effect<A, E>, options?: Effect.RunOptions) => Promise<Exit.Exit<A, E>>,
): Effect.Effect<SignatureFields, ESign | Cause.IllegalArgumentError> => {
    let signFailure: Option.Option<Cause.Cause<ESign>> = Option.none();
    const capture = (exit: Exit.Exit<Uint8Array, ESign>): Uint8Array => {
        if (Exit.isSuccess(exit)) {
            return exit.value;
        }
        signFailure = Option.some(exit.cause);
        return emptyBytes;
    };
    const makeSigner = (signal: AbortSignal) => ({
        algorithm: options.algorithm,
        sign: (data: Uint8Array) => runExit(options.sign(data), { signal }).then(capture),
    });
    return Effect.tryPromise({
        try: (signal) =>
            createSignature(descriptor, {
                label: options.label,
                components: options.components,
                parameters: options.parameters,
                signer: makeSigner(signal),
            }),
        catch: (cause) => (isSignatureError(cause) ? new Cause.IllegalArgumentError(cause.message) : new Cause.UnknownError(cause)),
    }).pipe(
        Effect.catchIf(Cause.isUnknownError, ({ cause }) => Effect.die(cause)),
        Effect.flatMap((fields) => Option.match(signFailure, { onNone: () => Effect.succeed(fields), onSome: Effect.failCause })),
    );
};

const selectLabels = (configured: string | undefined, dictionary: ReadonlyMap<string, Item | InnerList>): Effect.Effect<Array.NonEmptyReadonlyArray<string>, WebhookError> => {
    if (configured !== undefined) {
        return Effect.succeed([configured]);
    }
    const labels = [...dictionary.keys()];
    return Array.isReadonlyArrayNonEmpty(labels) ? Effect.succeed(labels) : WebhookError.of({ _tag: 'Unsigned' }, 'signature')();
};

const selectCandidateKeys = (keys: readonly VerifyKey[], keyid: string | undefined): readonly VerifyKey[] => {
    if (keyid === undefined) {
        return keys;
    }
    const matching = keys.filter((key) => key.keyid === keyid);
    return matching.length > 0 ? matching : keys.filter((key) => key.keyid === undefined);
};

const verifyWithLabel = (
    descriptor: RequestDescriptor,
    label: string,
    inputMember: Item | InnerList | undefined,
    protocol: {
        readonly algorithm: Algorithm;
        readonly components: readonly SignatureComponent[];
        readonly tag: string | undefined;
    },
    keys: readonly VerifyKey[],
    input: { readonly now: DateTime.Utc; readonly tolerance: Duration.Duration },
    runExit: <A, E>(effect: Effect.Effect<A, E>, options?: Effect.RunOptions) => Promise<Exit.Exit<A, E>>,
): Effect.Effect<Result.Result<{ readonly verified: VerifiedSignature; readonly matchedKey: VerifyKey }, CryptoError.CryptoError>, WebhookError> => {
    const finiteTolerance = Duration.isFinite(input.tolerance);
    const toleranceSeconds = finiteTolerance ? Math.max(0, Math.floor(Duration.toSeconds(input.tolerance))) : infinityClockSkew;
    let verifyFailure: Option.Option<Cause.Cause<CryptoError.CryptoError>> = Option.none();
    let matchedKey: Option.Option<VerifyKey> = Option.none();
    const capture = (exit: Exit.Exit<Option.Option<VerifyKey>, CryptoError.CryptoError>): boolean => {
        if (Exit.isFailure(exit)) {
            verifyFailure = Option.some(exit.cause);
            return false;
        }
        matchedKey = exit.value;
        return Option.isSome(exit.value);
    };
    const makeResolver = (signal: AbortSignal) => (candidate: { readonly parameters: SignatureParameters }) => {
        const active = selectCandidateKeys(keys, candidate.parameters.keyid);
        return {
            algorithm: protocol.algorithm,
            verify: (data: Uint8Array, signature: Uint8Array) =>
                runExit(
                    Effect.findFirst(active, (key) => key.verify(signature, data)),
                    { signal },
                ).then(capture),
        };
    };
    const onVerifyFailure = (error: SignatureError) =>
        Option.match(verifyFailure, {
            onNone: () => classifySignatureError(error, inputMember, protocol.components, input.now, finiteTolerance ? toleranceSeconds : undefined),
            onSome: (cause) =>
                Result.match(Cause.findError(cause), {
                    onSuccess: (cryptoError) => cryptoError.pipe(Result.fail, Effect.succeed),
                    onFailure: Effect.failCause,
                }),
        });
    const onVerifySuccess = (verified: VerifiedSignature) =>
        Option.match(matchedKey, {
            onNone: WebhookError.of({ _tag: 'Mismatch' }, 'signature'),
            onSome: (key) => Effect.succeed(Result.succeed({ verified, matchedKey: key })),
        });
    return Effect.tryPromise({
        try: (signal) =>
            verifySignature(descriptor, {
                label,
                policy: {
                    algorithms: [protocol.algorithm],
                    requiredComponents: protocol.components,
                    requiredParameters: ['created'],
                    now: DateTime.toEpochSeconds(input.now),
                    ...(finiteTolerance ? { maxAge: 0, clockSkew: toleranceSeconds } : { clockSkew: infinityClockSkew }),
                    ...(protocol.tag === undefined ? {} : { validate: ({ parameters }) => parameters.tag === protocol.tag }),
                },
                resolveVerifier: makeResolver(signal),
            }),
        catch: (cause) => (isSignatureError(cause) ? cause : new Cause.UnknownError(cause)),
    }).pipe(
        Effect.catchIf(Cause.isUnknownError, ({ cause }) => Effect.die(cause)),
        Effect.matchEffect({ onFailure: onVerifyFailure, onSuccess: onVerifySuccess }),
    );
};

const canonicalItemIdentity = ([name, params]: Item): string | undefined => {
    if (typeof name !== 'string') {
        return undefined;
    }
    const ordered = new Map([...params].toSorted(([left], [right]) => left.localeCompare(right)));
    return serializeItem(name, ordered);
};

const canonicalComponentIdentity = (entry: SignatureComponent): string => {
    if (typeof entry === 'string') {
        return componentIdentity(entry);
    }
    const ordered = Object.fromEntries(Record.toEntries(entry.parameters).toSorted(([left], [right]) => left.localeCompare(right)));
    return componentIdentity(component(entry.name, ordered));
};

const classifyPolicyViolation = (error: SignatureError, inputMember: Item | InnerList | undefined, requiredComponents: readonly SignatureComponent[], now: DateTime.Utc, toleranceSeconds: number | undefined): WebhookError => {
    if (inputMember === undefined || !isInnerList(inputMember)) {
        return WebhookError.of({ _tag: 'Unsigned' }, 'signature')(error);
    }
    const present = new Set(inputMember[0].map(canonicalItemIdentity).filter((value) => value !== undefined));
    if (requiredComponents.some((required) => !present.has(canonicalComponentIdentity(required)))) {
        return WebhookError.of({ _tag: 'Unsigned' }, 'signature')(error);
    }
    const parameters: ReadonlyMap<string, unknown> = inputMember[1];
    const created = parameters.get('created');
    if (typeof created !== 'number') {
        return WebhookError.of({ _tag: 'Unsigned' }, 'signature')(error);
    }
    if (toleranceSeconds !== undefined) {
        const nowSeconds = DateTime.toEpochSeconds(now);
        if (created > nowSeconds + toleranceSeconds) {
            return WebhookError.of({ _tag: 'Stale', skew: Duration.abs(DateTime.distance(now, DateTime.fromEpochSeconds(created))) }, 'signature')(error);
        }
        const expires = parameters.get('expires');
        if (typeof expires === 'number' && expires < nowSeconds - toleranceSeconds) {
            return WebhookError.of({ _tag: 'Stale', skew: Duration.abs(DateTime.distance(now, DateTime.fromEpochSeconds(expires))) }, 'signature')(error);
        }
        if (nowSeconds - created > toleranceSeconds) {
            return WebhookError.of({ _tag: 'Stale', skew: Duration.abs(DateTime.distance(now, DateTime.fromEpochSeconds(created))) }, 'signature')(error);
        }
    }
    return WebhookError.of({ _tag: 'Mismatch' }, 'signature')(error);
};

const classifySignatureError = (error: SignatureError, inputMember: Item | InnerList | undefined, requiredComponents: readonly SignatureComponent[], now: DateTime.Utc, toleranceSeconds: number | undefined): WebhookError =>
    Match.value(error.code).pipe(
        Match.whenOr('MissingField', 'MalformedField', 'LabelRequired', 'LabelMismatch', 'DuplicateLabel', 'InvalidComponent', 'DuplicateComponent', 'UnsupportedFeature', () => WebhookError.of({ _tag: 'Unsigned' }, 'signature')(error)),
        Match.when('PolicyViolation', () => classifyPolicyViolation(error, inputMember, requiredComponents, now, toleranceSeconds)),
        Match.whenOr('AlgorithmMismatch', 'VerificationFailed', 'ResolverFailed', () => WebhookError.of({ _tag: 'Mismatch' }, 'signature')(error)),
        Match.exhaustive,
    );

const selectWebhookError = (errors: Array.NonEmptyReadonlyArray<WebhookError>): WebhookError => Array.reduce(Array.tailNonEmpty(errors), Array.headNonEmpty(errors), (best, next) => (failureRanks[next.reason._tag] > failureRanks[best.reason._tag] ? next : best));

const verifyContentDigest = (algorithm: ContentDigestAlgorithm, digestFn: ((body: Uint8Array) => Effect.Effect<Uint8Array>) | undefined, headers: Headers.Headers, body: Uint8Array): Effect.Effect<void, WebhookError> =>
    Effect.gen(function* () {
        if (digestFn === undefined) {
            return yield* WebhookError.of({ _tag: 'Mismatch' }, 'content-digest')();
        }
        const raw = yield* Effect.fromOption(Headers.get(headers, 'content-digest'), WebhookError.of({ _tag: 'Unsigned' }, 'content-digest'));
        const dictionary = yield* Effect.try({
            try: () => parseDictionary(raw),
            catch: WebhookError.of({ _tag: 'Unsigned' }, 'content-digest'),
        });
        const entry = dictionary.get(algorithm);
        if (entry === undefined || isInnerList(entry) || !(entry[0] instanceof ArrayBuffer)) {
            return yield* WebhookError.of({ _tag: 'Unsigned' }, 'content-digest')();
        }
        const expected = yield* digestFn(body);
        return Mac.timingSafeEqual(expected, new Uint8Array(entry[0])) ? undefined : yield* WebhookError.of({ _tag: 'Mismatch' }, 'content-digest')();
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { HttpSignature };
