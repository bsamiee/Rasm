import { hash, timingSafeEqual } from 'node:crypto';
import { AlgorithmRegistry, getCrypto, parseCertificate as parseCertificateBlob, parsePublicKey, serializePublicKey, SSH, type SshCertificateType, type SshDigestAlgorithm, SshPrivateKey, SshPublicKey, type SshPublicKeyBlob, SshReader, SshSignature, SshWriter } from '@peculiar/ssh';
import { run } from '@rasm/process/run';
import { Array, DateTime, Duration, Effect, Option, Order, pipe, Redacted, Result, Schema, String } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Base64 } from 'effect/encoding';
import { Host as Address } from 'effect/net';
import { SshError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type PublicKey = typeof PublicKey.Type;
type KeyAlgorithm = 'ed25519' | 'ecdsa-p256' | 'ecdsa-p384' | 'ecdsa-p521' | { readonly name: 'rsa'; readonly modulusLength?: 2048 | 3072 | 4096 | undefined };
type KeyType = 'ed25519' | 'ecdsa' | 'rsa' | 'ed25519-sk' | 'ecdsa-sk';
interface KeyPair {
    readonly privateKey: Redacted.Redacted<string>;
    readonly publicKey: PublicKey;
    readonly fingerprint: string;
}
interface CertificateInfo {
    readonly type: SshCertificateType;
    readonly keyId: string;
    readonly serial: bigint;
    readonly principals: readonly string[];
    readonly validAfter: Option.Option<DateTime.Utc>;
    readonly validBefore: Option.Option<DateTime.Utc>;
    readonly publicKey: PublicKey;
    readonly signatureKey: PublicKey;
    readonly criticalOptions: Readonly<Record<string, string>>;
    readonly extensions: Readonly<Record<string, string>>;
    readonly raw: string;
}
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
interface DecodedCertificate {
    readonly keyType: string;
    readonly publicKey: SshPublicKeyBlob;
    readonly serial: bigint;
    readonly type: SshCertificateType;
    readonly keyId: string;
    readonly principals: readonly string[];
    readonly validAfter: bigint;
    readonly validBefore: bigint;
    readonly criticalOptions: Readonly<Record<string, string>>;
    readonly extensions: Readonly<Record<string, string>>;
    readonly signatureKey: SshPublicKeyBlob;
    readonly signature: Uint8Array;
    readonly signedData: Uint8Array;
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
const encoder = new TextEncoder();

// --- [MODELS] --------------------------------------------------------------------------

const PublicKey = Schema.String.check(
    Schema.isPattern(publicKeyLine),
    Schema.makeFilter(
        (line) =>
            Result.isSuccess(
                Result.try(() => {
                    const blob = parsePublicKey(line);
                    const [encoded] = line.slice(blob.type.length + 1).split(' ');
                    if (Base64.encode(blob.keyData) !== encoded || blob.keyData.length <= 4 + encoder.encode(blob.type).length) {
                        throw new Error('non-canonical or empty key payload');
                    }
                }),
            ),
        { expected: 'OpenSSH public key' },
    ),
);
const ScanHost = Schema.Union([Schema.IpAddressFromString, Schema.DomainNameFromString]);
const ScanPort = Schema.Port.check(Schema.isGreaterThan(0));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePublicKey = Schema.decodeResult(PublicKey);
const parseBlob = (publicKey: string) =>
    pipe(
        decodePublicKey(publicKey),
        Result.mapError(SshError.of({ _tag: 'Protocol', detail: 'invalid public key' }, 'ssh-key')),
        Result.flatMap((valid) => Result.try({ try: () => parsePublicKey(valid), catch: SshError.of({ _tag: 'Protocol', detail: 'invalid public key' }, 'ssh-key') })),
    );
const digestBlob = (keyData: Uint8Array, algorithm: SshDigestAlgorithm) => `${digestPrefix[algorithm]}:${hash(algorithm, keyData, 'base64').replace(/[=]+$/u, '')}`;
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
    const sorted = Object.entries(options).toSorted(([a], [b]) => Order.String(a, b));
    for (const [name, value] of sorted) {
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
const decodePrincipals = (bytes: Uint8Array) => {
    const reader = new SshReader(bytes);
    const principals: string[] = [];
    while (reader.remaining() > 0) {
        principals.push(reader.readString());
    }
    return principals;
};
const parseCertificateWire = (keyData: Uint8Array): Result.Result<DecodedCertificate, SshError> =>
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
            const signatureKeyType = new SshReader(signatureKeyData).readString();
            const signatureKey = parsePublicKey(`${signatureKeyType} ${Base64.encode(signatureKeyData)}`);
            const signedData = keyData.subarray(0, reader.getOffset());
            const signature = readLengthBytes(reader);
            if (reader.remaining() !== 0) {
                throw new Error('trailing bytes after certificate signature');
            }
            return { keyType, publicKey, serial, type, keyId, principals, validAfter, validBefore, criticalOptions, extensions, signatureKey, signature, signedData };
        },
        catch: SshError.of({ _tag: 'Protocol', detail: 'invalid certificate' }, 'ssh-key'),
    });
const parseCertificateString = (certificate: string) =>
    pipe(
        Result.try({ try: () => parseCertificateBlob(certificate), catch: SshError.of({ _tag: 'Protocol', detail: 'invalid certificate' }, 'ssh-key') }),
        Result.flatMap(({ keyData }) => parseCertificateWire(keyData)),
    );
const fingerprint = (publicKey: string, algorithm: SshDigestAlgorithm = 'sha256'): Result.Result<string, SshError> =>
    Result.flatMap(parseBlob(publicKey), ({ type, keyData }) => {
        if (AlgorithmRegistry.certTypeToKeyType(type) === undefined) {
            return Result.succeed(digestBlob(keyData, algorithm));
        }
        return Result.map(parseCertificateWire(keyData), ({ publicKey: subject }) => digestBlob(subject.keyData, algorithm));
    });
const timestampToDateTime = (seconds: bigint) => (seconds === maxUint64 ? Option.none<DateTime.Utc>() : DateTime.make(Number(seconds) * 1000));
const toTimestampSeconds = (instant: DateTime.DateTime) => BigInt(Math.floor(DateTime.toEpochMillis(instant) / 1000));
const toKeyAlgorithm = (algorithm: KeyAlgorithm) => {
    if (typeof algorithm === 'string') {
        return algorithm;
    }
    return algorithm.modulusLength === undefined ? { name: algorithm.name } : { name: algorithm.name, modulusLength: algorithm.modulusLength };
};
const equalBytes = (left: Uint8Array, right: Uint8Array) => left.length === right.length && timingSafeEqual(left, right);
const secureBytes = (size: number) => Effect.flatMap(Effect.serviceOption(SecureRandom.SecureRandom), Option.match({ onNone: () => Effect.sync(() => SecureRandom.randomBytesUnsafe(size)), onSome: (random) => random.randomBytes(size) }));
const parseScannedLine = (line: string): Result.Result<string, unknown> => {
    const trimmed = line.trim();
    if (trimmed.length === 0 || trimmed.startsWith('#')) {
        return Result.failVoid;
    }
    const parts = trimmed.split(/\s+/u);
    if (parts.length < 3) {
        return Result.failVoid;
    }
    return decodePublicKey(parts.slice(1).join(' '));
};
const resolveValidity = Effect.fnUntraced(function* (options: IssueCertificateOptions) {
    if (options.validBefore !== undefined && options.validFor !== undefined) {
        return yield* SshError.of({ _tag: 'Protocol', detail: 'validBefore and validFor are mutually exclusive' }, 'ssh-key')();
    }
    const now = yield* DateTime.now;
    const afterInstant = options.validAfter === undefined ? now : yield* Effect.fromOption(DateTime.make(options.validAfter)).pipe(Effect.mapError(SshError.of({ _tag: 'Protocol', detail: 'invalid validAfter' }, 'ssh-key')));
    const afterSec = toTimestampSeconds(afterInstant);
    if (afterSec < 0n || afterSec > maxUint64) {
        return yield* SshError.of({ _tag: 'Protocol', detail: 'validAfter out of uint64 range' }, 'ssh-key')();
    }
    if (options.validBefore !== undefined) {
        const beforeInstant = yield* Effect.fromOption(DateTime.make(options.validBefore)).pipe(Effect.mapError(SshError.of({ _tag: 'Protocol', detail: 'invalid validBefore' }, 'ssh-key')));
        const beforeSec = toTimestampSeconds(beforeInstant);
        return beforeSec > afterSec && beforeSec <= maxUint64 ? { afterSec, beforeSec } : yield* SshError.of({ _tag: 'Protocol', detail: 'validBefore must exceed validAfter within uint64 range' }, 'ssh-key')();
    }
    const validFor = yield* Effect.fromOption(Duration.fromInput(options.validFor ?? defaultValidity)).pipe(Effect.mapError(SshError.of({ _tag: 'Protocol', detail: 'invalid validFor' }, 'ssh-key')));
    if (Duration.isLessThanOrEqualTo(validFor, Duration.zero)) {
        return yield* SshError.of({ _tag: 'Protocol', detail: 'validFor must be positive' }, 'ssh-key')();
    }
    if (!Duration.isFinite(validFor)) {
        return { afterSec, beforeSec: maxUint64 };
    }
    const beforeSec = toTimestampSeconds(DateTime.addDuration(afterInstant, validFor));
    return beforeSec > afterSec && beforeSec <= maxUint64 ? { afterSec, beforeSec } : yield* SshError.of({ _tag: 'Protocol', detail: 'validity window must span at least one second' }, 'ssh-key')();
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const SshKey = {
    PublicKey,
    fingerprint,
    generate: Effect.fn('SshKey.generate')(function* (algorithm: KeyAlgorithm = 'ed25519') {
        const pair = yield* Effect.tryPromise({
            try: () => SSH.createKeyPair(toKeyAlgorithm(algorithm)),
            catch: SshError.of({ _tag: 'Protocol', detail: 'key generation' }, 'ssh-key'),
        });
        const [privatePem, publicKey] = yield* Effect.all(
            [Effect.tryPromise({ try: () => pair.privateKey.toSSH(), catch: SshError.of({ _tag: 'Protocol', detail: 'private key export' }, 'ssh-key') }), Effect.tryPromise({ try: () => pair.publicKey.toSSH(), catch: SshError.of({ _tag: 'Protocol', detail: 'public key export' }, 'ssh-key') })],
            { concurrency: 'unbounded' },
        );
        const digest = digestBlob(pair.publicKey.getBlob().keyData, 'sha256');
        return { privateKey: Redacted.make(privatePem), publicKey, fingerprint: digest } satisfies KeyPair;
    }),
    parseCertificate: Effect.fn('SshKey.parseCertificate')(function* (certificate: string) {
        const parsed = yield* Effect.fromResult(parseCertificateString(certificate));
        return {
            type: parsed.type,
            keyId: parsed.keyId,
            serial: parsed.serial,
            principals: parsed.principals,
            validAfter: timestampToDateTime(parsed.validAfter),
            validBefore: timestampToDateTime(parsed.validBefore),
            publicKey: serializePublicKey(parsed.publicKey),
            signatureKey: serializePublicKey(parsed.signatureKey),
            criticalOptions: parsed.criticalOptions,
            extensions: parsed.extensions,
            raw: certificate.trim(),
        } satisfies CertificateInfo;
    }),
    issueCertificate: Effect.fn('SshKey.issueCertificate')(function* (options: IssueCertificateOptions) {
        if (!printableToken.test(options.keyId)) {
            return yield* SshError.of({ _tag: 'Protocol', detail: 'invalid keyId' }, 'ssh-key')();
        }
        if (options.principals.some((principal) => !printableToken.test(principal))) {
            return yield* SshError.of({ _tag: 'Protocol', detail: 'invalid principal' }, 'ssh-key')();
        }
        const serial = options.serial ?? new SshReader(yield* secureBytes(8)).readUint64();
        if (serial < 0n || serial > maxUint64) {
            return yield* SshError.of({ _tag: 'Protocol', detail: 'serial out of uint64 range' }, 'ssh-key')();
        }
        const { afterSec, beforeSec } = yield* resolveValidity(options);
        const [subjectPub, caPrivate] = yield* Effect.all(
            [
                Effect.tryPromise({ try: () => SshPublicKey.fromSSH(options.publicKey), catch: SshError.of({ _tag: 'Protocol', detail: 'invalid subject public key' }, 'ssh-key') }),
                Effect.tryPromise({ try: () => SshPrivateKey.fromSSH(Redacted.value(options.caPrivateKey)), catch: SshError.of({ _tag: 'Protocol', detail: 'invalid CA private key' }, 'ssh-key') }),
            ],
            { concurrency: 'unbounded' },
        );
        const caPublic = yield* Effect.tryPromise({
            try: () => caPrivate.getPublicKey(),
            catch: SshError.of({ _tag: 'Protocol', detail: 'CA public key derivation' }, 'ssh-key'),
        });
        const certType = options.type ?? 'user';
        const subjectBinding = AlgorithmRegistry.get(subjectPub.keyType);
        const caBinding = AlgorithmRegistry.get(caPublic.keyType);
        const extensions = options.extensions ?? (certType === 'user' ? defaultUserExtensions : {});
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
        writeLengthBytes(writer, encodeOptionMap(options.criticalOptions ?? {}));
        writeLengthBytes(writer, encodeOptionMap(extensions));
        writer.writeUint32(0);
        writeLengthBytes(writer, caPublic.getBlob().keyData);
        const unsigned = writer.toUint8Array();
        const rawSignature = yield* Effect.tryPromise({
            try: () => caBinding.sign({ privateKey: caPrivate.toWebCrypto(), data: unsigned, crypto: getCrypto() }),
            catch: SshError.of({ _tag: 'Protocol', detail: 'certificate signing' }, 'ssh-key'),
        });
        writeLengthBytes(writer, caBinding.encodeSignature({ signature: new Uint8Array(rawSignature), algo: caBinding.getSignatureAlgo() }));
        return `${certKeyType} ${Base64.encode(writer.toUint8Array())}`;
    }),
    verifyCertificate: Effect.fn('SshKey.verifyCertificate')(function* (certificate: string, options: VerifyCertificateOptions) {
        const parsed = yield* Effect.fromResult(parseCertificateString(certificate));
        const caPublic = yield* Effect.tryPromise({
            try: () => SshPublicKey.fromSSH(options.caPublicKey),
            catch: SshError.of({ _tag: 'Protocol', detail: 'invalid CA public key' }, 'ssh-key'),
        });
        if (!equalBytes(caPublic.getBlob().keyData, parsed.signatureKey.keyData)) {
            return false;
        }
        const at = options.at === undefined ? yield* DateTime.now : yield* Effect.fromOption(DateTime.make(options.at)).pipe(Effect.mapError(SshError.of({ _tag: 'Protocol', detail: 'invalid verification time' }, 'ssh-key')));
        const ts = toTimestampSeconds(at);
        if (parsed.validAfter >= parsed.validBefore || ts < parsed.validAfter || (parsed.validBefore !== maxUint64 && ts >= parsed.validBefore)) {
            return false;
        }
        if (options.type !== undefined && parsed.type !== options.type) {
            return false;
        }
        if (options.principal !== undefined) {
            const matched = parsed.principals.includes(options.principal) || (options.allowWildcardPrincipal === true && parsed.principals.length === 0);
            if (!matched) {
                return false;
            }
        }
        const knownCritical = new Set(options.knownCriticalOptions);
        if (Object.keys(parsed.criticalOptions).some((name) => !knownCritical.has(name))) {
            return false;
        }
        const sshSig = Result.getOrUndefined(Result.try(() => SshSignature.parse(parsed.signature)));
        if (sshSig === undefined) {
            return false;
        }
        const allowed = allowedSignatureAlgos[caPublic.keyType];
        if (allowed === undefined || !allowed.includes(sshSig.algorithm)) {
            return false;
        }
        const sigBinding = AlgorithmRegistry.get(sshSig.algorithm);
        const decodedSig = Result.getOrUndefined(Result.try(() => sigBinding.decodeSignature({ signature: parsed.signature })));
        if (decodedSig === undefined) {
            return false;
        }
        const cryptoKey = yield* Effect.tryPromise({
            try: () => caPublic.toWebCrypto(getCrypto()),
            catch: SshError.of({ _tag: 'Protocol', detail: 'CA public key import' }, 'ssh-key'),
        });
        return yield* Effect.tryPromise({
            try: () => sigBinding.verify({ publicKey: cryptoKey, signature: decodedSig.signature, data: parsed.signedData, crypto: getCrypto() }),
            catch: SshError.of({ _tag: 'Protocol', detail: 'certificate verification' }, 'ssh-key'),
        });
    }),
    scan: Effect.fn('SshKey.scan')(function* (host: string, options?: ScanOptions) {
        const target = yield* Schema.decodeEffect(ScanHost)(host).pipe(Effect.mapError(SshError.of({ _tag: 'Protocol', detail: 'invalid host' }, host)));
        const port = options?.port === undefined ? Option.none<number>() : Option.some(yield* Schema.decodeEffect(ScanPort)(options.port).pipe(Effect.mapError(SshError.of({ _tag: 'Protocol', detail: 'invalid port' }, host))));
        const timeout =
            options?.timeout === undefined
                ? Option.none<Duration.Duration>()
                : Option.some(
                      yield* Effect.fromOption(Duration.fromInput(options.timeout)).pipe(
                          Effect.filterOrFail(
                              (duration) => Duration.isGreaterThan(duration, Duration.zero),
                              () => undefined,
                          ),
                          Effect.mapError(SshError.of({ _tag: 'Protocol', detail: 'invalid timeout' }, host)),
                      ),
                  );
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
