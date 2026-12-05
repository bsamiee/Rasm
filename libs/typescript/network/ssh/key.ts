import { Buffer } from 'node:buffer';
import { hash, timingSafeEqual } from 'node:crypto';
import { AlgorithmRegistry, getCrypto, parseCertificate as parseCertificateBlob, parsePublicKey, serializePublicKey, SSH, type SshCertificateType, type SshDigestAlgorithm, SshPrivateKey, SshPublicKey, SshReader, SshWriter } from '@peculiar/ssh';
import { run } from '@rasm/process/run';
import { Array, DateTime, Duration, Effect, Option, Order, pipe, Predicate, Redacted, Result, Schema, String, UndefinedOr } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Host as Address } from 'effect/net';
import { SshError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type KeyAlgorithm = 'ed25519' | 'ecdsa-p256' | 'ecdsa-p384' | 'ecdsa-p521' | { readonly name: 'rsa'; readonly modulusLength?: 2048 | 3072 | 4096 | undefined };
type KeyType = 'ed25519' | 'ecdsa' | 'rsa' | 'ed25519-sk' | 'ecdsa-sk';
interface IssueCertificateOptions {
    readonly publicKey: string;
    readonly caPrivateKey: Redacted.Redacted<string>;
    readonly keyId: string;
    readonly principals: Array.NonEmptyReadonlyArray<string>;
    readonly type?: SshCertificateType | undefined;
    readonly serial?: bigint | undefined;
    readonly validAfter?: DateTime.DateTime.Input | undefined;
    readonly validBefore?: DateTime.DateTime.Input | undefined;
    readonly validFor?: Duration.Input | undefined;
    readonly criticalOptions?: Readonly<Record<string, string>> | undefined;
    readonly extensions?: Readonly<Record<string, string>> | undefined;
}
interface VerifyCertificateOptions {
    readonly caPublicKey: string;
    readonly principal?: string | undefined;
    readonly allowWildcardPrincipal?: boolean | undefined;
    readonly knownCriticalOptions?: readonly string[] | undefined;
    readonly type?: SshCertificateType | undefined;
    readonly at?: DateTime.DateTime.Input | undefined;
}
interface ScanOptions {
    readonly port?: number | undefined;
    readonly types?: readonly KeyType[] | undefined;
    readonly timeout?: Duration.Input | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const maxUint64 = 0xff_ff_ff_ff_ff_ff_ff_ffn;
const maxInt32 = 2_147_483_647;
const publicKeyLine = /^[a-z][a-z0-9-]+(?:@[a-z0-9.-]+)? [A-Za-z0-9+/]+={0,2}(?: [^\p{Cc}\p{Cs}\u2028\u2029\s](?:[^\p{Cc}\p{Cs}\u2028\u2029]*[^\p{Cc}\p{Cs}\u2028\u2029\s])?)?$/u;
const printableToken = /^[^\p{Cc}\p{Cs}\u2028\u2029]+$/u;
const digestPrefix: Readonly<Record<SshDigestAlgorithm, string>> = {
    sha256: 'SHA256',
    sha512: 'SHA512',
};
const defaultValidity = Duration.hours(8);
const defaultUserExtensions: Readonly<Record<string, string>> = {
    'permit-X11-forwarding': '',
    'permit-agent-forwarding': '',
    'permit-port-forwarding': '',
    'permit-pty': '',
    'permit-user-rc': '',
};
const allowedSignatureAlgos: Readonly<Record<string, readonly string[]>> = {
    'ssh-ed25519': ['ssh-ed25519'],
    'ecdsa-sha2-nistp256': ['ecdsa-sha2-nistp256'],
    'ecdsa-sha2-nistp384': ['ecdsa-sha2-nistp384'],
    'ecdsa-sha2-nistp521': ['ecdsa-sha2-nistp521'],
    'ssh-rsa': ['rsa-sha2-512', 'rsa-sha2-256'],
};
const ecdsaScalarBytes: Readonly<Record<string, number>> = {
    'ecdsa-sha2-nistp256': 32,
    'ecdsa-sha2-nistp384': 48,
    'ecdsa-sha2-nistp521': 66,
};

// --- [MODELS] --------------------------------------------------------------------------

const PublicKey = Schema.String.check(
    Schema.isPattern(publicKeyLine),
    Schema.makeFilter((line) => Result.isSuccess(parseValidPublicKey(line)), { expected: 'OpenSSH public key' }),
);
const ScanHost = Schema.Union([Schema.IpAddressFromString, Schema.DomainNameFromString]);
const ScanPort = Schema.Port.check(Schema.isGreaterThan(0));

// --- [OPERATIONS] ----------------------------------------------------------------------

const keyError = (detail: string) => SshError.of({ _tag: 'Protocol', detail }, 'ssh-key');
const parseValidPublicKey = (line: string) => {
    if (!publicKeyLine.test(line)) {
        return Result.fail(keyError('invalid public key')());
    }
    return Result.filterOrFail(
        Result.try({ try: () => parsePublicKey(line), catch: keyError('invalid public key') }),
        ({ type, keyData }) => {
            const [encoded] = line.slice(type.length + 1).split(' ');
            return keyData.toBase64() === encoded && keyData.length > 4 + Buffer.byteLength(type);
        },
        keyError('invalid public key'),
    );
};
const digestBlob = (keyData: Uint8Array, algorithm: SshDigestAlgorithm) => `${digestPrefix[algorithm]}:${hash(algorithm, keyData, 'buffer').toBase64({ omitPadding: true })}`;
const readLengthBytes = (reader: SshReader) => reader.readBytes(reader.readUint32());
const writeLengthBytes = (writer: SshWriter, bytes: Uint8Array) => {
    writer.writeUint32(bytes.length);
    writer.writeBytes(bytes);
};
const decodeOptionMap = (bytes: Uint8Array): Readonly<Record<string, string>> => {
    const reader = new SshReader(bytes);
    const entries: [string, string][] = [];
    while (reader.remaining() > 0) {
        const name = reader.readString();
        const previous = entries.at(-1)?.[0];
        if (previous !== undefined && name <= previous) {
            throw new Error(`unsorted or duplicate option ${name}`);
        }
        const data = readLengthBytes(reader);
        if (data.length === 0) {
            entries.push([name, '']);
        } else {
            const inner = new SshReader(data);
            const value = inner.readString();
            if (inner.remaining() !== 0) {
                throw new Error(`trailing bytes in option ${name}`);
            }
            entries.push([name, value]);
        }
    }
    return Object.fromEntries(entries);
};
const encodeOptionMap = (options: Readonly<Record<string, string>>) => {
    const writer = new SshWriter();
    for (const [name, value] of Object.entries(options).toSorted(([a], [b]) => Order.String(a, b))) {
        writer.writeString(name);
        if (value.length === 0) {
            writer.writeUint32(0);
        } else {
            const inner = new SshWriter();
            inner.writeString(value);
            writeLengthBytes(writer, inner.toUint8Array());
        }
    }
    return writer.toUint8Array();
};
const validateOptionMap = (options: Readonly<Record<string, string>>) => Object.entries(options).every(([name, value]) => printableToken.test(name) && !value.includes('\0'));
const decodePrincipals = (bytes: Uint8Array) => {
    const reader = new SshReader(bytes);
    const principals: string[] = [];
    while (reader.remaining() > 0) {
        principals.push(reader.readString());
    }
    return principals;
};
const parseCertificateWire = (keyData: Uint8Array) =>
    Result.try({
        try: () => {
            const reader = new SshReader(keyData);
            const certType = reader.readString();
            readLengthBytes(reader);
            const keyType = AlgorithmRegistry.certTypeToKeyType(certType);
            if (keyType === undefined) {
                throw new Error(`unsupported certificate type ${certType}`);
            }
            const publicKey = AlgorithmRegistry.get(keyType).parsePublicKey(reader);
            const serial = reader.readUint64();
            const rawType = reader.readUint32();
            if (rawType !== 1 && rawType !== 2) {
                throw new Error(`invalid certificate type ${rawType}`);
            }
            const type: SshCertificateType = rawType === 1 ? 'user' : 'host';
            const keyId = reader.readString();
            const principals = decodePrincipals(readLengthBytes(reader));
            const validAfter = reader.readUint64();
            const validBefore = reader.readUint64();
            const criticalOptions = decodeOptionMap(readLengthBytes(reader));
            const extensions = decodeOptionMap(readLengthBytes(reader));
            readLengthBytes(reader);
            const signatureKeyData = readLengthBytes(reader);
            const sigKeyReader = new SshReader(signatureKeyData);
            const signatureKeyType = sigKeyReader.readString();
            const signatureKey = AlgorithmRegistry.get(signatureKeyType).parsePublicKey(sigKeyReader);
            if (sigKeyReader.remaining() !== 0) {
                throw new Error('trailing bytes in certificate signature key');
            }
            const signedData = keyData.subarray(0, reader.getOffset());
            const signature = readLengthBytes(reader);
            if (reader.remaining() !== 0) {
                throw new Error('trailing bytes after certificate signature');
            }
            return { keyType, publicKey, serial, type, keyId, principals, validAfter, validBefore, criticalOptions, extensions, signatureKey, signature, signedData };
        },
        catch: keyError('invalid certificate'),
    });
const parseCertificateString = (certificate: string) =>
    pipe(
        Result.try({ try: () => parseCertificateBlob(certificate), catch: keyError('invalid certificate') }),
        Result.flatMap(({ keyData }) => parseCertificateWire(keyData)),
    );
const timestampToDateTime = (seconds: bigint): Result.Result<Option.Option<DateTime.Utc>, SshError> => {
    if (seconds === maxUint64) {
        return Result.succeed(Option.none());
    }
    const instant = DateTime.make(Number(seconds) * 1000);
    return Option.isSome(instant) ? Result.succeed(instant) : Result.fail(keyError(`certificate timestamp out of range: ${seconds}`)());
};
const toTimestampSeconds = (instant: DateTime.DateTime) => BigInt(Math.floor(DateTime.toEpochMillis(instant) / 1000));
const secureBytes = (size: number) => Effect.flatMap(Effect.serviceOption(SecureRandom.SecureRandom), Option.match({ onNone: () => Effect.sync(() => SecureRandom.randomBytesUnsafe(size)), onSome: (random) => random.randomBytes(size) }));
const parseScannedLine = (line: string): Result.Result<string, unknown> => {
    if (!String.hasNonWhitespace(line)) {
        return Result.failVoid;
    }
    const trimmed = line.trim();
    if (trimmed.startsWith('#')) {
        return Result.failVoid;
    }
    const parts = trimmed.split(/\s+/u);
    if (parts.length < 3) {
        return Result.failVoid;
    }
    const candidate = parts.slice(1).join(' ');
    return Result.map(parseValidPublicKey(candidate), () => candidate);
};
const resolveValidity = Effect.fnUntraced(function* (options: IssueCertificateOptions) {
    if (options.validBefore !== undefined && options.validFor !== undefined) {
        return yield* keyError('validBefore and validFor are mutually exclusive')();
    }
    const now = yield* DateTime.now;
    const afterInstant = options.validAfter === undefined ? now : yield* Effect.fromOption(DateTime.make(options.validAfter)).pipe(Effect.mapError(keyError('invalid validAfter')));
    const afterSec = toTimestampSeconds(afterInstant);
    if (afterSec < 0n) {
        return yield* keyError('validAfter out of uint64 range')();
    }
    if (options.validBefore !== undefined) {
        const beforeInstant = yield* Effect.fromOption(DateTime.make(options.validBefore)).pipe(Effect.mapError(keyError('invalid validBefore')));
        const beforeSec = toTimestampSeconds(beforeInstant);
        return beforeSec > afterSec ? { afterSec, beforeSec } : yield* keyError('validBefore must exceed validAfter within uint64 range')();
    }
    const validFor = yield* Effect.fromOption(Duration.fromInput(options.validFor ?? defaultValidity)).pipe(Effect.mapError(keyError('invalid validFor')));
    if (Duration.isLessThanOrEqualTo(validFor, Duration.zero)) {
        return yield* keyError('validFor must be positive')();
    }
    if (!Duration.isFinite(validFor)) {
        return { afterSec, beforeSec: maxUint64 };
    }
    const beforeSec = toTimestampSeconds(DateTime.addDuration(afterInstant, validFor));
    return beforeSec > afterSec ? { afterSec, beforeSec } : yield* keyError('validity window must span at least one second')();
});
const decodeLegacySignature = (signature: Uint8Array, allowed: readonly string[]) =>
    UndefinedOr.liftThrowable(() => {
        const reader = new SshReader(signature);
        const algo = reader.readString();
        const payload = readLengthBytes(reader);
        if (reader.remaining() !== 0 || !allowed.includes(algo)) {
            throw new Error('invalid signature');
        }
        const scalarLen = ecdsaScalarBytes[algo];
        if (scalarLen !== undefined) {
            const sigReader = new SshReader(payload);
            const r = sigReader.readMpInt();
            const s = sigReader.readMpInt();
            const rLen = r.length > 1 && r[0] === 0 ? r.length - 1 : r.length;
            const sLen = s.length > 1 && s[0] === 0 ? s.length - 1 : s.length;
            if (sigReader.remaining() !== 0 || rLen > scalarLen || sLen > scalarLen) {
                throw new Error('invalid ecdsa signature');
            }
        }
        const binding = AlgorithmRegistry.get(algo);
        return { binding, decoded: binding.decodeSignature({ signature }) };
    })();

// --- [COMPOSITION] ---------------------------------------------------------------------

const SshKey = {
    PublicKey,
    fingerprint: (publicKey: string, algorithm: SshDigestAlgorithm = 'sha256'): Result.Result<string, SshError> =>
        Result.flatMap(parseValidPublicKey(publicKey), ({ type, keyData }) => (AlgorithmRegistry.certTypeToKeyType(type) === undefined ? Result.succeed(digestBlob(keyData, algorithm)) : Result.map(parseCertificateWire(keyData), ({ publicKey: subject }) => digestBlob(subject.keyData, algorithm)))),
    generate: Effect.fn('SshKey.generate')(function* (algorithm: KeyAlgorithm = 'ed25519') {
        const spec = Predicate.isString(algorithm) ? algorithm : { name: algorithm.name, ...(algorithm.modulusLength === undefined ? {} : { modulusLength: algorithm.modulusLength }) };
        const pair = yield* Effect.tryPromise({
            try: () => SSH.createKeyPair(spec),
            catch: keyError('key generation'),
        });
        const [privatePem, publicKey] = yield* Effect.all([Effect.tryPromise({ try: () => pair.privateKey.toSSH(), catch: keyError('private key export') }), Effect.tryPromise({ try: () => pair.publicKey.toSSH(), catch: keyError('public key export') })], { concurrency: 'unbounded' });
        return { privateKey: Redacted.make(privatePem), publicKey, fingerprint: digestBlob(pair.publicKey.getBlob().keyData, 'sha256') };
    }),
    parseCertificate: Effect.fn('SshKey.parseCertificate')(function* (certificate: string) {
        const parsed = yield* Effect.fromResult(parseCertificateString(certificate));
        const validAfter = yield* Effect.fromResult(timestampToDateTime(parsed.validAfter));
        const validBefore = yield* Effect.fromResult(timestampToDateTime(parsed.validBefore));
        return {
            type: parsed.type,
            keyId: parsed.keyId,
            serial: parsed.serial,
            principals: parsed.principals,
            validAfter,
            validBefore,
            publicKey: serializePublicKey(parsed.publicKey),
            signatureKey: serializePublicKey(parsed.signatureKey),
            criticalOptions: parsed.criticalOptions,
            extensions: parsed.extensions,
            raw: certificate.trim(),
        };
    }),
    issueCertificate: Effect.fn('SshKey.issueCertificate')(function* (options: IssueCertificateOptions) {
        const certType = options.type ?? 'user';
        if (!printableToken.test(options.keyId)) {
            return yield* keyError('invalid keyId')();
        }
        if (options.principals.some((principal) => !printableToken.test(principal))) {
            return yield* keyError('invalid principal')();
        }
        const criticalOptions = options.criticalOptions ?? {};
        const extensions = options.extensions ?? (certType === 'user' ? defaultUserExtensions : {});
        if (!validateOptionMap(criticalOptions) || !validateOptionMap(extensions)) {
            return yield* keyError('invalid certificate option')();
        }
        const serial = options.serial ?? new SshReader(yield* secureBytes(8)).readUint64();
        if (serial < 0n || serial > maxUint64) {
            return yield* keyError('serial out of uint64 range')();
        }
        const { afterSec, beforeSec } = yield* resolveValidity(options);
        const [subjectPub, caPrivate] = yield* Effect.all(
            [Effect.tryPromise({ try: () => SshPublicKey.fromSSH(options.publicKey), catch: keyError('invalid subject public key') }), Effect.tryPromise({ try: () => SshPrivateKey.fromSSH(Redacted.value(options.caPrivateKey)), catch: keyError('invalid CA private key') })],
            { concurrency: 'unbounded' },
        );
        const caPublic = yield* Effect.tryPromise({ try: () => caPrivate.getPublicKey(), catch: keyError('CA public key derivation') });
        const subjectBinding = AlgorithmRegistry.get(subjectPub.keyType);
        const caBinding = AlgorithmRegistry.get(caPublic.keyType);
        const writer = new SshWriter();
        const certKeyType = subjectBinding.getCertificateType();
        writer.writeString(certKeyType);
        writeLengthBytes(writer, yield* secureBytes(32));
        subjectBinding.writePublicKey(writer, subjectPub.getBlob());
        writer.writeUint64(serial);
        writer.writeUint32(certType === 'user' ? 1 : 2);
        writer.writeString(options.keyId);
        const principalsWriter = new SshWriter();
        for (const principal of options.principals) {
            principalsWriter.writeString(principal);
        }
        writeLengthBytes(writer, principalsWriter.toUint8Array());
        writer.writeUint64(afterSec);
        writer.writeUint64(beforeSec);
        writeLengthBytes(writer, encodeOptionMap(criticalOptions));
        writeLengthBytes(writer, encodeOptionMap(extensions));
        writer.writeUint32(0);
        writeLengthBytes(writer, caPublic.getBlob().keyData);
        const unsigned = writer.toUint8Array();
        const rawSignature = yield* Effect.tryPromise({
            try: () => caBinding.sign({ privateKey: caPrivate.toWebCrypto(), data: unsigned, crypto: getCrypto() }),
            catch: keyError('certificate signing'),
        });
        writeLengthBytes(writer, caBinding.encodeSignature({ signature: new Uint8Array(rawSignature), algo: caBinding.getSignatureAlgo() }));
        return `${certKeyType} ${writer.toUint8Array().toBase64()}`;
    }),
    verifyCertificate: Effect.fn('SshKey.verifyCertificate')(function* (certificate: string, options: VerifyCertificateOptions) {
        const parsed = yield* Effect.fromResult(parseCertificateString(certificate));
        const caPublic = yield* Effect.tryPromise({ try: () => SshPublicKey.fromSSH(options.caPublicKey), catch: keyError('invalid CA public key') });
        const caKeyData = caPublic.getBlob().keyData;
        if (caKeyData.length !== parsed.signatureKey.keyData.length || !timingSafeEqual(caKeyData, parsed.signatureKey.keyData)) {
            return false;
        }
        const at = options.at === undefined ? yield* DateTime.now : yield* Effect.fromOption(DateTime.make(options.at)).pipe(Effect.mapError(keyError('invalid verification time')));
        const ts = toTimestampSeconds(at);
        const knownCritical = new Set(options.knownCriticalOptions);
        const principalOk = options.principal === undefined || parsed.principals.includes(options.principal) || (options.allowWildcardPrincipal === true && parsed.principals.length === 0);
        if (parsed.validAfter >= parsed.validBefore || ts < parsed.validAfter || (parsed.validBefore !== maxUint64 && ts >= parsed.validBefore) || (options.type !== undefined && parsed.type !== options.type) || !principalOk || Object.keys(parsed.criticalOptions).some((name) => !knownCritical.has(name))) {
            return false;
        }
        const allowed = allowedSignatureAlgos[caPublic.keyType];
        const verifiedSig = allowed === undefined ? undefined : decodeLegacySignature(parsed.signature, allowed);
        if (verifiedSig === undefined) {
            return false;
        }
        const cryptoKey = yield* Effect.tryPromise({ try: () => caPublic.toWebCrypto(getCrypto()), catch: keyError('CA public key import') });
        return yield* Effect.tryPromise({
            try: () => verifiedSig.binding.verify({ publicKey: cryptoKey, signature: verifiedSig.decoded.signature, data: parsed.signedData, crypto: getCrypto() }),
            catch: keyError('certificate verification'),
        });
    }),
    scan: Effect.fn('SshKey.scan')(function* (host: string, options?: ScanOptions) {
        const target = yield* Schema.decodeEffect(ScanHost)(host).pipe(Effect.mapError(SshError.of({ _tag: 'Protocol', detail: 'invalid host' }, host)));
        const port = options?.port === undefined ? Option.none() : Option.some(yield* Schema.decodeEffect(ScanPort)(options.port).pipe(Effect.mapError(SshError.of({ _tag: 'Protocol', detail: 'invalid port' }, host))));
        const parsedTimeout = options?.timeout === undefined ? undefined : Option.filter(Duration.fromInput(options.timeout), Duration.isGreaterThan(Duration.zero));
        const timeout = parsedTimeout === undefined ? Option.none() : Option.some(yield* Effect.fromOption(parsedTimeout).pipe(Effect.mapError(SshError.of({ _tag: 'Protocol', detail: 'invalid timeout' }, host))));
        const seconds = Option.flatMap(timeout, (duration) => (Duration.isFinite(duration) ? Option.some(Math.min(maxInt32, Math.max(1, Math.ceil(Duration.toSeconds(duration))))) : Option.none()));
        const types = options?.types === undefined ? [] : Array.dedupe(options.types);
        const args = Array.make('ssh-keyscan', '-q', ...Option.match(port, { onNone: () => [], onSome: (value) => ['-p', `${value}`] }), ...(types.length > 0 ? ['-t', types.join(',')] : []), ...Option.match(seconds, { onNone: () => [], onSome: (value) => ['-T', `${value}`] }), '--', Address.formatHost(target));
        const { stdout, stderr } = yield* run(args, { within: Option.getOrUndefined(timeout) }).pipe(
            Effect.catchTags({
                ExitError: (exit) => SshError.of({ _tag: 'Unreachable', output: exit.stderr.trim() }, host)(exit),
                TimeoutError: SshError.of({ _tag: 'Unreachable' }, host),
            }),
        );
        const keys = Array.filterMap(stdout.split('\n'), parseScannedLine);
        const detail = stderr.trim();
        return Array.isArrayNonEmpty(keys) ? keys : yield* SshError.of({ _tag: 'Unreachable', output: String.isNonEmpty(detail) ? detail : 'no host keys returned' }, host)();
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SshKey };
