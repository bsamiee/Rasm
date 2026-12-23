import { AlgorithmRegistry, getCrypto, parsePublicKey, SSH, SshCertificate, type SshCertificateType, type SshDigestAlgorithm, SshPrivateKey, SshPublicKey, SshReader, SshWriter } from '@peculiar/ssh';
import { run } from '@rasm/process/child/run';
import { Array, Bytes, DateTime, Duration, Effect, flow, Function, Match, Option, Order, pipe, Predicate, Record, Redacted, Result, Schema, String, UndefinedOr } from 'effect';
import { Digest, Mac, SecureRandom } from 'effect/crypto';
import { Host } from 'effect/net';
import { SshError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const maxUint64 = 0xff_ff_ff_ff_ff_ff_ff_ffn;
const publicKeyLine = /^[a-z][\-0-9a-z]+(?:@[\-.0-9a-z]+)? [+\/0-9A-Za-z]+={0,2}(?: [^\s\p{Cc}\p{Cs}](?:[^\p{Cc}\p{Cs}\u{2028}\u{2029}]*[^\s\p{Cc}\p{Cs}])?)?$/v;
const printableToken = /^[^\p{Cc}\p{Cs}\u{2028}\u{2029}]+$/v;
const digestAlgorithms = { sha256: Digest.sha256, sha512: Digest.sha512 } as const satisfies Record<SshDigestAlgorithm, Digest.Algorithm>;
const defaultUserExtensions: Record.ReadonlyRecord<string, string> = { 'permit-X11-forwarding': '', 'permit-agent-forwarding': '', 'permit-port-forwarding': '', 'permit-pty': '', 'permit-user-rc': '' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPort = Schema.is(Schema.Port);
const keyError = (detail: string) => SshError.from({ _tag: 'Protocol', detail }, 'ssh-key');
const tryKey = <A>(detail: string, task: () => Promise<A>) => Effect.tryPromise({ try: task, catch: keyError(detail) });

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

const wire = (...fields: readonly (string | number | bigint | Uint8Array)[]): Uint8Array => {
    const writer = new SshWriter();
    fields.forEach(
        Match.type<string | number | bigint | Uint8Array>().pipe(
            Match.when(Match.string, (text) => {
                writer.writeString(text);
            }),
            Match.when(Match.number, (count) => {
                writer.writeUint32(count);
            }),
            Match.when(Match.bigint, (count) => {
                writer.writeUint64(count);
            }),
            Match.orElse((bytes) => {
                writer.writeUint32(bytes.length);
                writer.writeBytes(bytes);
            }),
        ),
    );
    return writer.toUint8Array().slice();
};

const optionFields = (options: Record.ReadonlyRecord<string, string>) => wire(...Array.sortWith(Record.toEntries(options), ([name]) => name, Order.String).flatMap(([name, value]) => [name, value === '' ? '' : wire(value)]));

const decodeCertDate = (date: Date): Effect.Effect<Option.Option<DateTime.Utc>, SshError> => (Number.isNaN(date.getTime()) ? Effect.succeedNone : Effect.fromOption(DateTime.make(date), keyError('certificate timestamp out of range')).pipe(Effect.asSome));

const toEpochSecondsBigInt = (date: Date): Option.Option<bigint> => Option.liftPredicate(date.getTime(), Number.isFinite).pipe(Option.map((millis) => BigInt(Math.floor(millis / 1000))));

const SshKey = {
    PublicKey: Schema.String.check(Schema.makeFilter((line) => Result.isSuccess(parseValidPublicKey(line)), { expected: 'OpenSSH public key' })),
    fingerprint: Effect.fn('SshKey.fingerprint')(function* (publicKey: string, algorithm: SshDigestAlgorithm = 'sha256') {
        const parsed = yield* Effect.fromResult(parseValidPublicKey(publicKey));
        const isCert = AlgorithmRegistry.certTypeToKeyType(parsed.type) !== undefined;
        const digest = yield* Option.match(yield* Effect.serviceOption(Digest.Digest), {
            onSome: (service) => {
                const keyBytes = isCert ? tryKey('invalid certificate', () => SshCertificate.fromSSH(publicKey)).pipe(Effect.map((cert) => cert.publicKey.getBlob().keyData)) : Effect.succeed(parsed.keyData);
                return keyBytes.pipe(Effect.flatMap((bytes) => service.digest(digestAlgorithms[algorithm], bytes)));
            },
            onNone: () =>
                Match.value({ isCert, knownKey: Result.isSuccess(Result.try(() => AlgorithmRegistry.get(parsed.type))) }).pipe(
                    Match.when({ isCert: true }, () => tryKey('invalid certificate', () => SshCertificate.fromSSH(publicKey).then((cert) => cert.publicKey.thumbprint(algorithm)))),
                    Match.when({ knownKey: true }, () => tryKey('invalid public key', () => SshPublicKey.fromSSH(publicKey).then((key) => key.thumbprint(algorithm)))),
                    Match.orElse(() => tryKey('key fingerprint', () => getCrypto().subtle.digest(digestAlgorithms[algorithm].name, new Uint8Array(parsed.keyData))).pipe(Effect.map((buffer) => new Uint8Array(buffer)))),
                ),
        });
        return formatDigest(algorithm, digest);
    }),
    generate: Effect.fn('SshKey.generate')(function* (algorithm: 'ed25519' | 'ecdsa-p256' | 'ecdsa-p384' | 'ecdsa-p521' | { readonly name: 'rsa'; readonly modulusLength?: 2048 | 3072 | 4096 } = 'ed25519') {
        const pair = yield* tryKey('key generation', () => SSH.createKeyPair(algorithm));
        const [privatePem, publicKey, digest] = yield* Effect.all([tryKey('private key export', () => pair.privateKey.toSSH()), tryKey('public key export', () => pair.publicKey.toSSH()), tryKey('key fingerprint', () => pair.publicKey.thumbprint('sha256'))], { concurrency: 'unbounded' });
        return { privateKey: Redacted.make(privatePem), publicKey, fingerprint: formatDigest('sha256', digest) };
    }),
    parseCertificate: Effect.fn('SshKey.parseCertificate')(function* (certificate: string) {
        const parsed = yield* tryKey('invalid certificate', () => SshCertificate.fromSSH(certificate));
        const [validAfter, validBefore, publicKey, signatureKey] = yield* Effect.all([decodeCertDate(parsed.validAfter), decodeCertDate(parsed.validBefore), tryKey('certificate public key export', () => parsed.publicKey.toSSH()), tryKey('certificate signature key export', () => parsed.signatureKey.toSSH())], {
            concurrency: 'unbounded',
        });
        const { criticalOptions, extensions } = yield* Effect.try({
            try: () => {
                const reader = new SshReader(parsed.toBlob().keyData);
                const field = () => reader.readBytes(reader.readUint32());
                const options = () => Record.fromEntries(Array.unfold(new SshReader(field()), (held) => (held.remaining() === 0 ? Option.none() : Option.some([[held.readString(), held.readUint32() === 0 ? '' : held.readString()] as const, held] as const))));
                Array.makeBy(2, field);
                AlgorithmRegistry.get(parsed.publicKey.keyType).parsePublicKey(reader);
                reader.seek(reader.getOffset() + 12);
                Array.makeBy(2, field);
                reader.seek(reader.getOffset() + 16);
                return { criticalOptions: options(), extensions: options() };
            },
            catch: keyError('invalid certificate'),
        });
        return { type: parsed.certType, keyId: parsed.keyId, serial: parsed.serial, principals: parsed.principals, validAfter, validBefore, publicKey, signatureKey, criticalOptions, extensions, raw: certificate.trim() };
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
        yield* Record.findFirst(
            {
                'invalid keyId': !printableToken.test(options.keyId),
                'invalid principal': !options.principals.every((principal) => printableToken.test(principal)),
                'invalid certificate option': !Record.every(criticalOptions, validOption) || !Record.every(extensions, validOption),
                'validBefore and validFor are mutually exclusive': options.validBefore !== undefined && options.validFor !== undefined,
                'serial out of uint64 range': options.serial !== undefined && (options.serial < 0n || options.serial > maxUint64),
            },
            Function.identity,
        ).pipe(
            Option.map(([detail]) => keyError(detail)()),
            Effect.transposeOption,
        );
        const afterInstant = yield* Effect.filterOrFail(options.validAfter === undefined ? DateTime.now : Effect.fromOption(DateTime.make(options.validAfter), keyError('invalid validAfter')), (instant) => DateTime.toEpochSeconds(instant) >= 0, keyError('validAfter out of uint64 range'));
        const afterSec = BigInt(DateTime.toEpochSeconds(afterInstant));
        const beforeSec = yield* UndefinedOr.match(options.validBefore, {
            onDefined: (input) =>
                Effect.fromOption(DateTime.make(input), keyError('invalid validBefore')).pipe(
                    Effect.map((instant) => BigInt(DateTime.toEpochSeconds(instant))),
                    Effect.filterOrFail(
                        (sec) => sec > afterSec,
                        () => keyError('validBefore must exceed validAfter within uint64 range')(),
                    ),
                ),
            onUndefined: () =>
                Effect.fromOption(Duration.fromInput(options.validFor ?? Duration.hours(8)), keyError('invalid validFor')).pipe(
                    Effect.flatMap(
                        Match.type<Duration.Duration>().pipe(
                            Match.when(Predicate.not(Duration.isPositive), () => keyError('validFor must be positive')()),
                            Match.when(Predicate.not(Duration.isFinite), () => Effect.succeed(maxUint64)),
                            Match.orElse((span) => {
                                const sec = BigInt(afterInstant.pipe(DateTime.addDuration(span), DateTime.toEpochSeconds));
                                return sec > afterSec ? Effect.succeed(sec) : Effect.fail(keyError('validity window must span at least one second')());
                            }),
                        ),
                    ),
                ),
        });
        const entropy = new SshReader(yield* Option.match(yield* Effect.serviceOption(SecureRandom.SecureRandom), { onNone: () => Effect.sync(() => SecureRandom.randomBytesUnsafe(40)), onSome: (service) => service.randomBytes(40) }));
        const nonce = entropy.readBytes(32);
        const serial = options.serial ?? entropy.readUint64();
        const [subjectPub, caPrivate] = yield* Effect.all([tryKey('invalid subject public key', () => SshPublicKey.fromSSH(options.publicKey)), tryKey('invalid CA private key', () => SshPrivateKey.fromSSH(Redacted.value(options.caPrivateKey)))], { concurrency: 'unbounded' });
        const caPublic = yield* tryKey('CA public key derivation', () => caPrivate.getPublicKey());
        const { authority, type, stated } = yield* Effect.try({
            try: () => {
                const { type: keyType, keyData } = subjectPub.getBlob();
                const certificateType = AlgorithmRegistry.get(keyType).getCertificateType();
                return {
                    authority: AlgorithmRegistry.get(caPublic.keyType),
                    type: certificateType,
                    stated: Bytes.concat([wire(certificateType, nonce), keyData.subarray(wire(keyType).length), wire(serial, certType === 'user' ? 1 : 2, options.keyId, wire(...options.principals), afterSec, beforeSec, optionFields(criticalOptions), optionFields(extensions), '', caPublic.getBlob().keyData)]),
                };
            },
            catch: keyError('certificate signing'),
        });
        const signature = yield* tryKey('certificate signing', () => authority.sign({ privateKey: caPrivate.toWebCrypto(), data: stated, crypto: getCrypto() }));
        return `${type} ${Bytes.concat([stated, wire(authority.encodeSignature({ signature: new Uint8Array(signature), algo: authority.getSignatureAlgo() }))]).toBase64()}`;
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
    scan: Effect.fn('SshKey.scan')(function* (host: string, options?: { readonly port?: number | undefined; readonly types?: readonly ('ed25519' | 'ecdsa' | 'rsa' | 'ed25519-sk' | 'ecdsa-sk')[] | undefined; readonly timeout?: Duration.Input | undefined }) {
        const target = yield* Host.hostFromString(host).pipe(Effect.fromResult, Effect.mapError(SshError.from({ _tag: 'Protocol', detail: 'invalid host' }, host)));
        const port = yield* Result.transposeMapOption(Option.fromUndefinedOr(options?.port), (value) => (isPort(value) && value > 0 ? Result.succeed(value) : Result.fail(SshError.of({ _tag: 'Protocol', detail: 'invalid port' }, host)))).pipe(Effect.fromResult);
        const timeout = yield* Result.transposeMapOption(Option.fromUndefinedOr(options?.timeout), (input) => Duration.fromInput(input).pipe(Option.filter(Duration.isPositive), Result.fromOption(SshError.from({ _tag: 'Protocol', detail: 'invalid timeout' }, host)))).pipe(Effect.fromResult);
        const seconds = pipe(timeout, Option.filter(Duration.isFinite), Option.map(flow(Duration.toSeconds, Math.ceil, Order.clamp(Order.Number)({ minimum: 1, maximum: 2_147_483_647 }))));
        const types = options?.types === undefined ? [] : Array.dedupe(options.types);
        const args = Array.make('ssh-keyscan', '-q', ...Option.match(port, { onNone: () => [], onSome: (value) => ['-p', `${value}`] }), ...(types.length > 0 ? ['-t', types.join(',')] : []), ...Option.match(seconds, { onNone: () => [], onSome: (value) => ['-T', `${value}`] }), '--', Host.formatHost(target));
        const { stdout, stderr } = yield* run(args, { within: Option.getOrUndefined(timeout) }).pipe(Effect.catchTags({ ExitError: (exit) => SshError.of({ _tag: 'Unreachable', output: exit.stderr }, host, exit), TimeoutError: SshError.from({ _tag: 'Unreachable' }, host) }));
        const keys = Iterator.from(String.linesIterator(stdout))
            .filter((line) => !line.trimStart().startsWith('#'))
            .map((line) => line.trim().split(/\s+/v).slice(1).join(' '))
            .filter((candidate) => Result.isSuccess(parseValidPublicKey(candidate)))
            .toArray();
        return Array.isArrayNonEmpty(keys) ? keys : yield* SshError.of({ _tag: 'Unreachable', output: String.hasNonWhitespace(stderr) ? stderr : 'no host keys returned' }, host);
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SshKey };
