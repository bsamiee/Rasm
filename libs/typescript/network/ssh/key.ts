import { AlgorithmRegistry, getCrypto, parsePublicKey, SSH, SshCertificate, type SshCertificateType, type SshDigestAlgorithm, SshPrivateKey, SshPublicKey, SshReader } from '@peculiar/ssh';
import { run } from '@rasm/process/run';
import { Array, DateTime, Duration, Effect, flow, Match, Option, Order, pipe, Record, Redacted, Result, Schema, String } from 'effect';
import { Digest, Mac, SecureRandom } from 'effect/crypto';
import * as Net from 'effect/net';
import { SshError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const maxUint64 = 0xff_ff_ff_ff_ff_ff_ff_ffn;
const publicKeyLine = /^[a-z][a-z0-9-]+(?:@[a-z0-9.-]+)? [A-Za-z0-9+/]+={0,2}(?: [^\p{Cc}\p{Cs}\u2028\u2029\s](?:[^\p{Cc}\p{Cs}\u2028\u2029]*[^\p{Cc}\p{Cs}\u2028\u2029\s])?)?$/u;
const printableToken = /^[^\p{Cc}\p{Cs}\u2028\u2029]+$/u;
const digestAlgorithms = {
    sha256: Digest.sha256,
    sha512: Digest.sha512,
} as const satisfies Record<SshDigestAlgorithm, Digest.Algorithm>;
const webCryptoAlgorithms = {
    sha256: 'SHA-256',
    sha512: 'SHA-512',
} as const satisfies Record<SshDigestAlgorithm, string>;
const defaultUserExtensions: Record.ReadonlyRecord<string, string> = {
    'permit-X11-forwarding': '',
    'permit-agent-forwarding': '',
    'permit-port-forwarding': '',
    'permit-pty': '',
    'permit-user-rc': '',
};

// --- [MODELS] --------------------------------------------------------------------------

const PublicKey = Schema.String.check(Schema.makeFilter((line) => Result.isSuccess(parseValidPublicKey(line)), { expected: 'OpenSSH public key' }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const keyError = (detail: string) => SshError.of({ _tag: 'Protocol', detail }, 'ssh-key');
const tryKey = <A>(detail: string, task: () => Promise<A>) => Effect.tryPromise({ try: task, catch: keyError(detail) });

const stripBase64Padding = (value: string) => value.replace(/[=]+$/u, '');

const formatDigest = (algorithm: SshDigestAlgorithm, bytes: Uint8Array) => `${algorithm.toUpperCase()}:${bytes.toBase64({ omitPadding: true })}`;

const parseValidPublicKey = (line: string) =>
    publicKeyLine.test(line)
        ? Result.try({ try: () => parsePublicKey(line), catch: keyError('invalid public key') }).pipe(
              Result.filterOrFail(({ type, keyData }) => {
                  const [encoded] = line.slice(type.length + 1).split(' ');
                  return keyData.toBase64() === encoded && keyData.length > 4 + type.length;
              }, keyError('invalid public key')),
          )
        : Result.fail(keyError('invalid public key')());

const validOption = (value: string, name: string) => printableToken.test(name) && !value.includes('\0');

const sortOptions = (options: Record.ReadonlyRecord<string, string>): Record<string, string> => Record.fromEntries(Array.sortWith(Record.toEntries(options), ([name]) => name, Order.String));

const thumbprintWithoutDigest = (publicKey: string, keyData: Uint8Array, algorithm: SshDigestAlgorithm, isCert: boolean, knownKey: boolean) => {
    const keyThumbprint = knownKey
        ? tryKey('invalid public key', () => SshPublicKey.fromSSH(publicKey, getCrypto()).then((key) => SSH.thumbprint(algorithm, key, 'ssh', getCrypto()))).pipe(Effect.map(stripBase64Padding))
        : tryKey('key fingerprint', () => getCrypto().subtle.digest(webCryptoAlgorithms[algorithm], new Uint8Array(keyData))).pipe(Effect.map((buffer) => formatDigest(algorithm, new Uint8Array(buffer))));
    return isCert ? tryKey('invalid certificate', () => SshCertificate.fromSSH(publicKey).then((cert) => SSH.thumbprint(algorithm, cert, 'ssh', getCrypto()))).pipe(Effect.map(stripBase64Padding)) : keyThumbprint;
};

const resolveValidBefore = Effect.fnUntraced(function* (afterInstant: DateTime.DateTime, afterSec: bigint, validBefore: DateTime.DateTime.Input | undefined, validFor: Duration.Input | undefined) {
    return yield* Option.fromUndefinedOr(validBefore).pipe(
        Option.match({
            onSome: Effect.fnUntraced(function* (beforeInput) {
                const beforeInstant = yield* Effect.fromOption(DateTime.make(beforeInput), keyError('invalid validBefore'));
                const beforeSec = BigInt(DateTime.toEpochSeconds(beforeInstant));
                return beforeSec > afterSec ? beforeSec : yield* keyError('validBefore must exceed validAfter within uint64 range')();
            }),
            onNone: Effect.fnUntraced(function* () {
                const span = yield* Effect.fromOption(Duration.fromInput(validFor ?? Duration.hours(8)), keyError('invalid validFor'));
                return yield* Match.value(span).pipe(
                    Match.when(
                        (value) => !Duration.isPositive(value),
                        () => keyError('validFor must be positive')(),
                    ),
                    Match.when(
                        (value) => !Duration.isFinite(value),
                        () => Effect.succeed(maxUint64),
                    ),
                    Match.orElse((finite) => {
                        const beforeSec = BigInt(afterInstant.pipe(DateTime.addDuration(finite), DateTime.toEpochSeconds));
                        return beforeSec > afterSec ? Effect.succeed(beforeSec) : keyError('validity window must span at least one second')();
                    }),
                );
            }),
        }),
    );
});

const decodeCertDate = (date: Date): Effect.Effect<Option.Option<DateTime.Utc>, SshError> => (Number.isNaN(date.getTime()) ? Effect.succeedNone : Effect.fromOption(DateTime.make(date), keyError('certificate timestamp out of range')).pipe(Effect.asSome));

const toEpochSecondsBigInt = (date: Date): Option.Option<bigint> => Option.liftPredicate(date.getTime(), Number.isFinite).pipe(Option.map((millis) => BigInt(Math.floor(millis / 1000))));

const readKeyscanLine = (line: string): Result.Result<string, void> => {
    const trimmed = line.trim();
    const parts = String.isNonEmpty(trimmed) && !trimmed.startsWith('#') ? trimmed.split(/\s+/u) : [];
    const candidate = parts.length >= 3 ? parts.slice(1).join(' ') : undefined;
    return candidate !== undefined && Result.isSuccess(parseValidPublicKey(candidate)) ? Result.succeed(candidate) : Result.failVoid;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const SshKey = {
    PublicKey,
    fingerprint: Effect.fn('SshKey.fingerprint')(function* (publicKey: string, algorithm: SshDigestAlgorithm = 'sha256') {
        const parsed = yield* Effect.fromResult(parseValidPublicKey(publicKey));
        const digestService = yield* Effect.serviceOption(Digest.Digest);
        const isCert = AlgorithmRegistry.certTypeToKeyType(parsed.type) !== undefined;
        const knownKey = Result.isSuccess(Result.try(() => AlgorithmRegistry.get(parsed.type)));
        return yield* Option.match(digestService, {
            onSome: (service) => {
                const keyBytes = isCert ? tryKey('invalid certificate', () => SshCertificate.fromSSH(publicKey)).pipe(Effect.map((cert) => cert.publicKey.getBlob().keyData)) : Effect.succeed(parsed.keyData);
                return keyBytes.pipe(
                    Effect.flatMap((bytes) => service.digest(digestAlgorithms[algorithm], bytes)),
                    Effect.map((bytes) => formatDigest(algorithm, bytes)),
                );
            },
            onNone: () => thumbprintWithoutDigest(publicKey, parsed.keyData, algorithm, isCert, knownKey),
        });
    }),
    generate: Effect.fn('SshKey.generate')(function* (algorithm: 'ed25519' | 'ecdsa-p256' | 'ecdsa-p384' | 'ecdsa-p521' | { readonly name: 'rsa'; readonly modulusLength?: 2048 | 3072 | 4096 } = 'ed25519') {
        const pair = yield* tryKey('key generation', () => SSH.createKeyPair(algorithm));
        const [privatePem, publicKey, rawFingerprint] = yield* Effect.all([tryKey('private key export', () => pair.privateKey.toSSH()), tryKey('public key export', () => pair.publicKey.toSSH()), tryKey('key fingerprint', () => SSH.thumbprint('sha256', pair.publicKey, 'ssh', getCrypto()))], {
            concurrency: 'unbounded',
        });
        return { privateKey: Redacted.make(privatePem), publicKey, fingerprint: stripBase64Padding(rawFingerprint) };
    }),
    parseCertificate: Effect.fn('SshKey.parseCertificate')(function* (certificate: string) {
        const parsed = yield* tryKey('invalid certificate', () => SshCertificate.fromSSH(certificate));
        const [validAfter, validBefore, publicKey, signatureKey] = yield* Effect.all([decodeCertDate(parsed.validAfter), decodeCertDate(parsed.validBefore), tryKey('certificate public key export', () => parsed.publicKey.toSSH()), tryKey('certificate signature key export', () => parsed.signatureKey.toSSH())], {
            concurrency: 'unbounded',
        });
        return { type: parsed.certType, keyId: parsed.keyId, serial: parsed.serial, principals: parsed.principals, validAfter, validBefore, publicKey, signatureKey, criticalOptions: parsed.criticalOptions, extensions: parsed.extensions, raw: certificate.trim() };
    }),
    issueCertificate: Effect.fn('SshKey.issueCertificate')(function* (options: {
        readonly publicKey: string;
        readonly caPrivateKey: Redacted.Redacted<string>;
        readonly keyId: string;
        readonly principals: Array.NonEmptyReadonlyArray<string>;
        readonly type?: SshCertificateType | undefined;
        readonly serial?: bigint | undefined;
        readonly validAfter?: DateTime.DateTime.Input | undefined;
        readonly validBefore?: DateTime.DateTime.Input | undefined;
        readonly validFor?: Duration.Input | undefined;
        readonly criticalOptions?: Record.ReadonlyRecord<string, string> | undefined;
        readonly extensions?: Record.ReadonlyRecord<string, string> | undefined;
    }) {
        const certType = options.type ?? 'user';
        const criticalOptions = options.criticalOptions ?? {};
        const extensions = options.extensions ?? (certType === 'user' ? defaultUserExtensions : {});
        yield* Effect.filterOrFail(Effect.succeed(options.keyId), (id) => printableToken.test(id), keyError('invalid keyId'));
        yield* Effect.filterOrFail(Effect.succeed(options.principals), (list) => list.every((principal) => printableToken.test(principal)), keyError('invalid principal'));
        yield* Effect.filterOrFail(Effect.succeed([criticalOptions, extensions] as const), ([crit, ext]) => Record.every(crit, validOption) && Record.every(ext, validOption), keyError('invalid certificate option'));
        yield* Effect.filterOrFail(Effect.succeed(options), ({ validBefore, validFor }) => validBefore === undefined || validFor === undefined, keyError('validBefore and validFor are mutually exclusive'));
        const afterInstant = options.validAfter === undefined ? yield* DateTime.now : yield* Effect.fromOption(DateTime.make(options.validAfter), keyError('invalid validAfter'));
        const afterSec = BigInt(DateTime.toEpochSeconds(afterInstant));
        yield* Effect.filterOrFail(Effect.succeed(afterSec), (sec) => sec >= 0n, keyError('validAfter out of uint64 range'));
        const beforeSec = yield* resolveValidBefore(afterInstant, afterSec, options.validBefore, options.validFor);
        const random = yield* Effect.serviceOption(SecureRandom.SecureRandom);
        const serial = options.serial ?? new SshReader(yield* Option.match(random, { onNone: () => Effect.sync(() => SecureRandom.randomBytesUnsafe(8)), onSome: (service) => service.randomBytes(8) })).readUint64();
        yield* Effect.filterOrFail(Effect.succeed(serial), (value) => value >= 0n && value <= maxUint64, keyError('serial out of uint64 range'));
        const [subjectPub, caPrivate] = yield* Effect.all([tryKey('invalid subject public key', () => SshPublicKey.fromSSH(options.publicKey)), tryKey('invalid CA private key', () => SshPrivateKey.fromSSH(Redacted.value(options.caPrivateKey)))], { concurrency: 'unbounded' });
        const caPublic = yield* tryKey('CA public key derivation', () => caPrivate.getPublicKey());
        const builder = SSH.createCertificate(subjectPub)
            .setSerial(serial)
            .setType(certType)
            .setKeyId(options.keyId)
            .setValidPrincipals([...options.principals])
            .setValidity(afterSec, beforeSec)
            .setCriticalOptions(sortOptions(criticalOptions))
            .setExtensions(sortOptions(extensions));
        const signed = yield* tryKey('certificate signing', () => builder.sign({ signatureKey: caPublic, privateKey: caPrivate.toWebCrypto(), crypto: getCrypto() }));
        return yield* tryKey('certificate export', () => signed.toSSH());
    }),
    verifyCertificate: Effect.fn('SshKey.verifyCertificate')(function* (
        certificate: string,
        options: { readonly caPublicKey: string; readonly principal?: string | undefined; readonly allowWildcardPrincipal?: boolean | undefined; readonly knownCriticalOptions?: readonly string[] | undefined; readonly type?: SshCertificateType | undefined; readonly at?: DateTime.DateTime.Input | undefined },
    ) {
        const [parsed, caPublic] = yield* Effect.all([tryKey('invalid certificate', () => SshCertificate.fromSSH(certificate)), tryKey('invalid CA public key', () => SshPublicKey.fromSSH(options.caPublicKey))], { concurrency: 'unbounded' });
        const at = options.at === undefined ? yield* DateTime.now : yield* Effect.fromOption(DateTime.make(options.at), keyError('invalid verification time'));
        const ts = BigInt(DateTime.toEpochSeconds(at));
        const validAfter = Option.getOrElse(toEpochSecondsBigInt(parsed.validAfter), () => maxUint64);
        const validBefore = Option.getOrElse(toEpochSecondsBigInt(parsed.validBefore), () => maxUint64);
        const knownCritical = new Set(options.knownCriticalOptions);
        const policyPassed =
            Mac.timingSafeEqual(caPublic.getBlob().keyData, parsed.signatureKey.getBlob().keyData) &&
            validAfter < validBefore &&
            ts >= validAfter &&
            (validBefore === maxUint64 || ts < validBefore) &&
            (options.type === undefined || parsed.certType === options.type) &&
            (options.principal === undefined || parsed.principals.includes(options.principal) || (options.allowWildcardPrincipal === true && parsed.principals.length === 0)) &&
            Record.every(parsed.criticalOptions, (_, name) => knownCritical.has(name));
        return policyPassed ? yield* tryKey('certificate verification', () => parsed.verify(caPublic, getCrypto())) : false;
    }),
    scan: Effect.fn('SshKey.scan')(function* (
        host: string,
        options?: {
            readonly port?: number | undefined;
            readonly types?: readonly ('ed25519' | 'ecdsa' | 'rsa' | 'ed25519-sk' | 'ecdsa-sk')[] | undefined;
            readonly timeout?: Duration.Input | undefined;
        },
    ) {
        const target = yield* Net.Host.hostFromString(host).pipe(Effect.fromResult, Effect.mapError(SshError.of({ _tag: 'Protocol', detail: 'invalid host' }, host)));
        const port = yield* Result.transposeMapOption(Option.fromUndefinedOr(options?.port), (value) => (Schema.is(Schema.Port)(value) && value > 0 ? Result.succeed(value) : Result.fail(SshError.of({ _tag: 'Protocol', detail: 'invalid port' }, host)()))).pipe(Effect.fromResult);
        const timeout = yield* Result.transposeMapOption(Option.fromUndefinedOr(options?.timeout), (input) => Duration.fromInput(input).pipe(Option.filter(Duration.isPositive), Result.fromOption(SshError.of({ _tag: 'Protocol', detail: 'invalid timeout' }, host)))).pipe(Effect.fromResult);
        const seconds = pipe(timeout, Option.filter(Duration.isFinite), Option.map(flow(Duration.toSeconds, Math.ceil, Order.clamp(Order.Number)({ minimum: 1, maximum: 2_147_483_647 }))));
        const types = options?.types === undefined ? [] : Array.dedupe(options.types);
        const args = Array.make('ssh-keyscan', '-q', ...Option.match(port, { onNone: () => [], onSome: (value) => ['-p', `${value}`] }), ...(types.length > 0 ? ['-t', types.join(',')] : []), ...Option.match(seconds, { onNone: () => [], onSome: (value) => ['-T', `${value}`] }), '--', Net.Host.formatHost(target));
        const { stdout, stderr } = yield* run(args, { within: Option.getOrUndefined(timeout) }).pipe(
            Effect.catchTags({
                ExitError: (exit) => SshError.of({ _tag: 'Unreachable', output: exit.stderr }, host)(exit),
                TimeoutError: SshError.of({ _tag: 'Unreachable' }, host),
            }),
        );
        const keys = Array.filterMap(String.linesIterator(stdout), readKeyscanLine);
        return Array.isArrayNonEmpty(keys) ? keys : yield* SshError.of({ _tag: 'Unreachable', output: String.hasNonWhitespace(stderr) ? stderr : 'no host keys returned' }, host)();
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SshKey };
