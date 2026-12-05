import { hash, timingSafeEqual } from 'node:crypto';
import { AlgorithmRegistry, getCrypto, parseCertificate as parseCertificateBlob, parsePublicKey, serializePublicKey, SSH, type SshCertificateType, type SshDigestAlgorithm, SshPrivateKey, SshPublicKey, SshReader, SshWriter } from '@peculiar/ssh';
import { run } from '@rasm/process/run';
import { Array, DateTime, Duration, Effect, flow, Option, Order, pipe, Record, Redacted, Result, Schema, String, UndefinedOr } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Host as Address, NetAddress } from 'effect/net';
import { SshError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const maxUint64 = 0xff_ff_ff_ff_ff_ff_ff_ffn;
const publicKeyLine = /^[a-z][a-z0-9-]+(?:@[a-z0-9.-]+)? [A-Za-z0-9+/]+={0,2}(?: [^\p{Cc}\p{Cs}\u2028\u2029\s](?:[^\p{Cc}\p{Cs}\u2028\u2029]*[^\p{Cc}\p{Cs}\u2028\u2029\s])?)?$/u;
const printableToken = /^[^\p{Cc}\p{Cs}\u2028\u2029]+$/u;
const signatureRules: Record.ReadonlyRecord<string, { readonly algos: readonly string[]; readonly scalarBytes?: number }> = {
    'ssh-ed25519': { algos: ['ssh-ed25519'] },
    'ecdsa-sha2-nistp256': { algos: ['ecdsa-sha2-nistp256'], scalarBytes: 32 },
    'ecdsa-sha2-nistp384': { algos: ['ecdsa-sha2-nistp384'], scalarBytes: 48 },
    'ecdsa-sha2-nistp521': { algos: ['ecdsa-sha2-nistp521'], scalarBytes: 66 },
    'ssh-rsa': { algos: ['rsa-sha2-512', 'rsa-sha2-256'] },
};

// --- [MODELS] --------------------------------------------------------------------------

const PublicKey = Schema.String.check(Schema.makeFilter((line) => Result.isSuccess(parseValidPublicKey(line)), { expected: 'OpenSSH public key' }));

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
            return keyData.toBase64() === encoded && keyData.length > 4 + type.length;
        },
        keyError('invalid public key'),
    );
};
const digestBlob = (keyData: Uint8Array, algorithm: SshDigestAlgorithm) => `${algorithm.toUpperCase()}:${hash(algorithm, keyData, 'buffer').toBase64({ omitPadding: true })}`;
const readLengthBytes = (reader: SshReader) => reader.readBytes(reader.readUint32());
const writeLengthBytes = (writer: SshWriter, bytes: Uint8Array) => {
    writer.writeUint32(bytes.length);
    writer.writeBytes(bytes);
};
const decodeOptionMap = (bytes: Uint8Array): Record.ReadonlyRecord<string, string> =>
    Record.fromEntries(
        Array.unfold({ reader: new SshReader(bytes), previous: Option.none<string>() }, ({ reader, previous }) => {
            if (reader.remaining() === 0) {
                return Option.none();
            }
            const name = reader.readString();
            if (Option.exists(previous, (prev) => name <= prev)) {
                throw new Error(`unsorted or duplicate option ${name}`);
            }
            const data = readLengthBytes(reader);
            const inner = data.length === 0 ? undefined : new SshReader(data);
            const value = inner === undefined ? '' : inner.readString();
            if (inner !== undefined && inner.remaining() !== 0) {
                throw new Error(`trailing bytes in option ${name}`);
            }
            return Option.some([[name, value] as const, { reader, previous: Option.some(name) }] as const);
        }),
    );
const encodeOptionMap = (options: Record.ReadonlyRecord<string, string>) => {
    const writer = new SshWriter();
    for (const [name, value] of Array.sortWith(Record.toEntries(options), ([entryName]) => entryName, Order.String)) {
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
            const principals = Array.unfold(new SshReader(readLengthBytes(reader)), (r) => (r.remaining() > 0 ? Option.some([r.readString(), r] as const) : Option.none()));
            const validAfter = reader.readUint64();
            const validBefore = reader.readUint64();
            const criticalOptions = decodeOptionMap(readLengthBytes(reader));
            const extensions = decodeOptionMap(readLengthBytes(reader));
            readLengthBytes(reader);
            const sigKeyReader = new SshReader(readLengthBytes(reader));
            const signatureKey = AlgorithmRegistry.get(sigKeyReader.readString()).parsePublicKey(sigKeyReader);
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
const resolveValidBefore = Effect.fnUntraced(function* (afterInstant: DateTime.DateTime, afterSec: bigint, validBefore: DateTime.DateTime.Input | undefined, validFor: Duration.Input | undefined) {
    if (validBefore !== undefined) {
        const beforeInstant = yield* Effect.fromOption(DateTime.make(validBefore), keyError('invalid validBefore'));
        const beforeSec = BigInt(DateTime.toEpochSeconds(beforeInstant));
        return beforeSec > afterSec ? beforeSec : yield* keyError('validBefore must exceed validAfter within uint64 range')();
    }
    const span = yield* Effect.fromOption(Duration.fromInput(validFor ?? Duration.hours(8)), keyError('invalid validFor'));
    if (!Duration.isPositive(span)) {
        return yield* keyError('validFor must be positive')();
    }
    if (!Duration.isFinite(span)) {
        return maxUint64;
    }
    const beforeSec = BigInt(DateTime.toEpochSeconds(DateTime.addDuration(afterInstant, span)));
    return beforeSec > afterSec ? beforeSec : yield* keyError('validity window must span at least one second')();
});
const decodeLegacySignature = UndefinedOr.liftThrowable((signature: Uint8Array, rule: { readonly algos: readonly string[]; readonly scalarBytes?: number }) => {
    const reader = new SshReader(signature);
    const algo = reader.readString();
    const payload = readLengthBytes(reader);
    if (reader.remaining() !== 0 || !rule.algos.includes(algo)) {
        return;
    }
    if (rule.scalarBytes !== undefined) {
        const sigReader = new SshReader(payload);
        const r = sigReader.readMpInt();
        const s = sigReader.readMpInt();
        const rLen = r.length > 1 && r[0] === 0 ? r.length - 1 : r.length;
        const sLen = s.length > 1 && s[0] === 0 ? s.length - 1 : s.length;
        if (sigReader.remaining() !== 0 || rLen > rule.scalarBytes || sLen > rule.scalarBytes) {
            return;
        }
    }
    const binding = AlgorithmRegistry.get(algo);
    return { binding, decoded: binding.decodeSignature({ signature }) };
});
const decodeTimestamp = (seconds: bigint) => (seconds === maxUint64 ? Effect.succeed(Option.none<DateTime.Utc>()) : Effect.fromOption(DateTime.make(Number(seconds) * 1000), keyError(`certificate timestamp out of range: ${seconds}`)).pipe(Effect.asSome));

// --- [COMPOSITION] ---------------------------------------------------------------------

const SshKey = {
    PublicKey,
    fingerprint: (publicKey: string, algorithm: SshDigestAlgorithm = 'sha256'): Result.Result<string, SshError> =>
        Result.flatMap(parseValidPublicKey(publicKey), ({ type, keyData }) => (AlgorithmRegistry.certTypeToKeyType(type) === undefined ? Result.succeed(digestBlob(keyData, algorithm)) : Result.map(parseCertificateWire(keyData), ({ publicKey: subject }) => digestBlob(subject.keyData, algorithm)))),
    generate: Effect.fn('SshKey.generate')(function* (algorithm: 'ed25519' | 'ecdsa-p256' | 'ecdsa-p384' | 'ecdsa-p521' | { readonly name: 'rsa'; readonly modulusLength?: 2048 | 3072 | 4096 } = 'ed25519') {
        const pair = yield* Effect.tryPromise({
            try: () => SSH.createKeyPair(algorithm),
            catch: keyError('key generation'),
        });
        const [privatePem, publicKey] = yield* Effect.all([Effect.tryPromise({ try: () => pair.privateKey.toSSH(), catch: keyError('private key export') }), Effect.tryPromise({ try: () => pair.publicKey.toSSH(), catch: keyError('public key export') })], { concurrency: 'unbounded' });
        return { privateKey: Redacted.make(privatePem), publicKey, fingerprint: digestBlob(pair.publicKey.getBlob().keyData, 'sha256') };
    }),
    parseCertificate: Effect.fn('SshKey.parseCertificate')(function* (certificate: string) {
        const parsed = yield* Effect.fromResult(parseCertificateString(certificate));
        const [validAfter, validBefore] = yield* Effect.all([decodeTimestamp(parsed.validAfter), decodeTimestamp(parsed.validBefore)]);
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
        if (!printableToken.test(options.keyId)) {
            return yield* keyError('invalid keyId')();
        }
        if (options.principals.some((principal) => !printableToken.test(principal))) {
            return yield* keyError('invalid principal')();
        }
        const criticalOptions = options.criticalOptions ?? {};
        const extensions = options.extensions ?? (certType === 'user' ? { 'permit-X11-forwarding': '', 'permit-agent-forwarding': '', 'permit-port-forwarding': '', 'permit-pty': '', 'permit-user-rc': '' } : {});
        if (!Record.every(criticalOptions, (value, name) => printableToken.test(name) && !value.includes('\0')) || !Record.every(extensions, (value, name) => printableToken.test(name) && !value.includes('\0'))) {
            return yield* keyError('invalid certificate option')();
        }
        if (options.validBefore !== undefined && options.validFor !== undefined) {
            return yield* keyError('validBefore and validFor are mutually exclusive')();
        }
        const afterInstant = options.validAfter === undefined ? yield* DateTime.now : yield* Effect.fromOption(DateTime.make(options.validAfter), keyError('invalid validAfter'));
        const afterSec = BigInt(DateTime.toEpochSeconds(afterInstant));
        if (afterSec < 0n) {
            return yield* keyError('validAfter out of uint64 range')();
        }
        const beforeSec = yield* resolveValidBefore(afterInstant, afterSec, options.validBefore, options.validFor);
        const random = yield* Effect.serviceOption(SecureRandom.SecureRandom);
        const randomBytes = (size: number) => Option.match(random, { onNone: () => Effect.sync(() => SecureRandom.randomBytesUnsafe(size)), onSome: (service) => service.randomBytes(size) });
        const serial = options.serial ?? new SshReader(yield* randomBytes(8)).readUint64();
        if (serial < 0n || serial > maxUint64) {
            return yield* keyError('serial out of uint64 range')();
        }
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
        writeLengthBytes(writer, yield* randomBytes(32));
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
    verifyCertificate: Effect.fn('SshKey.verifyCertificate')(function* (
        certificate: string,
        options: {
            readonly caPublicKey: string;
            readonly principal?: string | undefined;
            readonly allowWildcardPrincipal?: boolean | undefined;
            readonly knownCriticalOptions?: readonly string[] | undefined;
            readonly type?: SshCertificateType | undefined;
            readonly at?: DateTime.DateTime.Input | undefined;
        },
    ) {
        const parsed = yield* Effect.fromResult(parseCertificateString(certificate));
        const caPublic = yield* Effect.tryPromise({ try: () => SshPublicKey.fromSSH(options.caPublicKey), catch: keyError('invalid CA public key') });
        const caKeyData = caPublic.getBlob().keyData;
        if (caKeyData.length !== parsed.signatureKey.keyData.length || !timingSafeEqual(caKeyData, parsed.signatureKey.keyData)) {
            return false;
        }
        const at = options.at === undefined ? yield* DateTime.now : yield* Effect.fromOption(DateTime.make(options.at), keyError('invalid verification time'));
        const ts = BigInt(DateTime.toEpochSeconds(at));
        const knownCritical = new Set(options.knownCriticalOptions);
        if (
            parsed.validAfter >= parsed.validBefore ||
            ts < parsed.validAfter ||
            (parsed.validBefore !== maxUint64 && ts >= parsed.validBefore) ||
            (options.type !== undefined && parsed.type !== options.type) ||
            (options.principal !== undefined && !parsed.principals.includes(options.principal) && !(options.allowWildcardPrincipal === true && parsed.principals.length === 0)) ||
            !Record.every(parsed.criticalOptions, (_, name) => knownCritical.has(name))
        ) {
            return false;
        }
        const rule = signatureRules[caPublic.keyType];
        const verifiedSig = rule === undefined ? undefined : decodeLegacySignature(parsed.signature, rule);
        if (verifiedSig === undefined) {
            return false;
        }
        const cryptoKey = yield* Effect.tryPromise({ try: () => caPublic.toWebCrypto(getCrypto()), catch: keyError('CA public key import') });
        return yield* Effect.tryPromise({
            try: () => verifiedSig.binding.verify({ publicKey: cryptoKey, signature: verifiedSig.decoded.signature, data: parsed.signedData, crypto: getCrypto() }),
            catch: keyError('certificate verification'),
        });
    }),
    scan: Effect.fn('SshKey.scan')(function* (
        host: string,
        options?: {
            readonly port?: number | undefined;
            readonly types?: readonly ('ed25519' | 'ecdsa' | 'rsa' | 'ed25519-sk' | 'ecdsa-sk')[] | undefined;
            readonly timeout?: Duration.Input | undefined;
        },
    ) {
        const target = yield* Effect.fromResult(Result.orElse(NetAddress.ipFromString(host), () => Address.domainNameFromString(host))).pipe(Effect.mapError(SshError.of({ _tag: 'Protocol', detail: 'invalid host' }, host)));
        const port = yield* Effect.fromResult(Result.transposeMapOption(Option.fromUndefinedOr(options?.port), (value) => (Schema.is(Schema.Port)(value) && value > 0 ? Result.succeed(value) : Result.fail(SshError.of({ _tag: 'Protocol', detail: 'invalid port' }, host)()))));
        const timeout = yield* Effect.fromResult(Result.transposeMapOption(Option.fromUndefinedOr(options?.timeout), (input) => Result.fromOption(Option.filter(Duration.fromInput(input), Duration.isPositive), SshError.of({ _tag: 'Protocol', detail: 'invalid timeout' }, host))));
        const seconds = pipe(timeout, Option.filter(Duration.isFinite), Option.map(flow(Duration.toSeconds, Math.ceil, Order.clamp(Order.Number)({ minimum: 1, maximum: 2_147_483_647 }))));
        const types = options?.types === undefined ? [] : Array.dedupe(options.types);
        const args = Array.make('ssh-keyscan', '-q', ...Option.match(port, { onNone: () => [], onSome: (value) => ['-p', `${value}`] }), ...(types.length > 0 ? ['-t', types.join(',')] : []), ...Option.match(seconds, { onNone: () => [], onSome: (value) => ['-T', `${value}`] }), '--', Address.formatHost(target));
        const { stdout, stderr } = yield* run(args, { within: Option.getOrUndefined(timeout) }).pipe(
            Effect.catchTags({
                ExitError: (exit) => SshError.of({ _tag: 'Unreachable', output: exit.stderr }, host)(exit),
                TimeoutError: SshError.of({ _tag: 'Unreachable' }, host),
            }),
        );
        const keys = Array.filterMap(String.linesIterator(stdout), (line) => {
            const trimmed = line.trim();
            if (!String.isNonEmpty(trimmed) || trimmed.startsWith('#')) {
                return Result.failVoid;
            }
            const parts = trimmed.split(/\s+/u);
            if (parts.length < 3) {
                return Result.failVoid;
            }
            const candidate = parts.slice(1).join(' ');
            return Result.isSuccess(parseValidPublicKey(candidate)) ? Result.succeed(candidate) : Result.failVoid;
        });
        return Array.isArrayNonEmpty(keys) ? keys : yield* SshError.of({ _tag: 'Unreachable', output: String.hasNonWhitespace(stderr) ? stderr : 'no host keys returned' }, host)();
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SshKey };
