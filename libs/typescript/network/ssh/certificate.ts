import { AlgorithmRegistry, getCrypto, parsePublicKey, parseSignature, SshPrivateKey, SshPublicKey, SshReader } from '@peculiar/ssh';
import { Array, Bytes, Data, DateTime, Duration, Effect, Option, Order, Record, Redacted, Schema, SchemaIssue, SchemaTransformation, String } from 'effect';
import { Mac, SecureRandom } from 'effect/crypto';
import { SshError } from '#/errors';
import { SshKey } from '#/key';
import { Wire } from '#/wire';

// --- [VALUES] --------------------------------------------------------------------------

const FOREVER = 0xff_ff_ff_ff_ff_ff_ff_ffn;
const KEY_FIELDS = { 'ssh-ed25519': 1, 'ssh-rsa': 2, 'ecdsa-sha2-nistp256': 2, 'ecdsa-sha2-nistp384': 2, 'ecdsa-sha2-nistp521': 2, 'sk-ssh-ed25519@openssh.com': 2, 'sk-ecdsa-sha2-nistp256@openssh.com': 3 } as const;
const printable = /^[^\p{Cc}\p{Cs}\u{2028}\u{2029}]+$/v;
const roles = { user: { code: 1, extensions: { 'permit-X11-forwarding': '', 'permit-agent-forwarding': '', 'permit-port-forwarding': '', 'permit-pty': '', 'permit-user-rc': '' } }, host: { code: 2, extensions: {} } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

class SshCertificate extends Data.Class<{
    readonly type: keyof typeof roles;
    readonly keyId: string;
    readonly serial: bigint;
    readonly principals: readonly string[];
    readonly validAfter: Option.Option<DateTime.Utc>;
    readonly validBefore: Option.Option<DateTime.Utc>;
    readonly publicKey: SshKey;
    readonly authority: SshKey;
    readonly criticalOptions: Record.ReadonlyRecord<string, string>;
    readonly extensions: Record.ReadonlyRecord<string, string>;
    readonly signedData: Uint8Array;
    readonly signature: Uint8Array;
    readonly comment?: string;
}> {
    static readonly Line: Schema.Codec<SshCertificate, string> = Schema.String.pipe(
        Schema.decodeTo(
            Schema.instanceOf(SshCertificate),
            SchemaTransformation.transformEffect({ decode: (line, options) => Effect.try({ try: () => parseCertificate(parsePublicKey(line)), catch: () => new SchemaIssue.InvalidValue({ expected: 'OpenSSH certificate' }, line, options) }), encode: (certificate) => Effect.sync(() => certificate.toString()) }),
        ),
    );

    static readonly issue = Effect.fn('SshCertificate.issue')(function* (
        publicKey: SshKey,
        {
            authority,
            keyId,
            principals,
            type = 'user',
            criticalOptions = {},
            extensions = roles[type].extensions,
            ...validityOptions
        }: {
            readonly authority: Redacted.Redacted<string>;
            readonly keyId: string;
            readonly principals: Array.NonEmptyReadonlyArray<string>;
            readonly type?: keyof typeof roles | undefined;
            readonly serial?: bigint | undefined;
            readonly validAfter?: DateTime.DateTime.Input | undefined;
            readonly validBefore?: DateTime.DateTime.Input | Duration.Duration | undefined;
            readonly criticalOptions?: Record.ReadonlyRecord<string, string> | undefined;
            readonly extensions?: Record.ReadonlyRecord<string, string> | undefined;
        },
    ) {
        const entropy = new SshReader(yield* Option.match(yield* Effect.serviceOption(SecureRandom.SecureRandom), { onNone: () => Effect.sync(() => SecureRandom.randomBytesUnsafe(40)), onSome: (random) => random.randomBytes(40) }));
        const nonce = entropy.readBytes(32);
        const { serial = entropy.readUint64(), validBefore = Duration.hours(8) } = validityOptions;
        const from = yield* parseTime(validityOptions.validAfter, 'invalid validAfter');
        const after = toEpochSeconds(from);
        const before = yield* Duration.isDuration(validBefore) ? Effect.succeed(Duration.isFinite(validBefore) ? from.pipe(DateTime.addDuration(validBefore), toEpochSeconds) : FOREVER) : Effect.map(parseTime(validBefore, 'invalid validBefore'), toEpochSeconds);
        const requirements = [
            [printable.test(keyId), 'invalid keyId'],
            [principals.every((principal) => printable.test(principal)), 'invalid principal'],
            [Record.toEntries({ ...criticalOptions, ...extensions }).every(([name, value]) => printable.test(name) && !value.includes('\0')), 'invalid certificate option'],
            [serial >= 0n && serial <= FOREVER, 'serial out of uint64 range'],
            [after >= 0n && before > after, 'validity must start after 1970 and end after it starts'],
        ] as const;
        yield* Effect.forEach(requirements, ([isValid, detail]) => (isValid ? Effect.void : failure(detail)()), { discard: true });
        const signer = yield* attempt('invalid authority', () => SshPrivateKey.fromSSH(Redacted.value(authority)));
        const { keyData } = (yield* attempt('authority public key', () => signer.getPublicKey())).getBlob();
        const algorithm = AlgorithmRegistry.get(signer.keyType);
        const signedData = Wire.pack([certificateType(publicKey.type), nonce, { raw: publicKey.data.subarray(Wire.pack([publicKey.type]).length) }, serial, roles[type].code, keyId, principals, after, before, optionFields(criticalOptions), optionFields(extensions), '', keyData]);
        const signature = yield* attempt('certificate signing', () => algorithm.sign({ privateKey: signer.toWebCrypto(), data: signedData, crypto: getCrypto() }));
        return yield* Effect.try({ try: () => parseCertificate({ keyData: Bytes.concat([signedData, Wire.pack([algorithm.encodeSignature({ signature, algo: algorithm.getSignatureAlgo() })])]) }), catch: failure(`no certificate holds a ${publicKey.type} key`) });
    });

    override toString() {
        return [certificateType(this.publicKey.type), Bytes.concat([this.signedData, Wire.pack([this.signature])]).toBase64(), ...Array.fromNullishOr(this.comment)].join(' ');
    }

    verify(
        authority: SshKey,
        {
            type = this.type,
            principal,
            allowWildcardPrincipal = false,
            knownCriticalOptions = [],
            verifyTime,
        }: { readonly type?: keyof typeof roles | undefined; readonly principal?: string | undefined; readonly allowWildcardPrincipal?: boolean | undefined; readonly knownCriticalOptions?: readonly string[] | undefined; readonly verifyTime?: DateTime.DateTime.Input | undefined } = {},
    ) {
        const knownOptions = new Set(knownCriticalOptions);
        return Effect.gen({ self: this }, function* () {
            const now = yield* parseTime(verifyTime, 'invalid verification time');
            const isValid =
                Mac.timingSafeEqual(authority.data, this.authority.data) &&
                Option.exists(this.validAfter, Order.isLessThanOrEqualTo(DateTime.Order)(now)) &&
                Option.match(this.validBefore, { onNone: () => true, onSome: Order.isGreaterThan(DateTime.Order)(now) }) &&
                this.type === type &&
                (principal === undefined || this.principals.includes(principal) || (allowWildcardPrincipal && this.principals.length === 0)) &&
                Record.keys(this.criticalOptions).every((name) => knownOptions.has(name));
            const algorithm = AlgorithmRegistry.get(parseSignature(this.signature).algorithm);
            const key = yield* attempt('certificate authority key', () => new SshPublicKey(parsePublicKey(this.authority.toString())).toWebCrypto());
            return isValid && (yield* attempt('certificate verification', () => algorithm.verify({ publicKey: key, signature: algorithm.decodeSignature({ signature: this.signature }).signature, data: this.signedData, crypto: getCrypto() })));
        }).pipe(Effect.withSpan('SshCertificate.verify'));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const failure = (detail: string) => SshError.from({ _tag: 'Protocol', detail }, 'ssh-certificate');
const attempt = <A>(detail: string, task: () => Promise<A>) => Effect.tryPromise({ try: task, catch: failure(detail) });
const parseTime = (input: DateTime.DateTime.Input | undefined, detail: string) => (input === undefined ? DateTime.now : Effect.mapError(Effect.fromOption(DateTime.make(input)), failure(detail)));
const toEpochSeconds = (time: DateTime.DateTime) => BigInt(DateTime.toEpochSeconds(time));
const fromEpochSeconds = (seconds: bigint) => DateTime.make(Number(seconds) * 1000).pipe(Option.map(DateTime.toUtc));
const certificateType = (keyType: string) => `${keyType.replace('@openssh.com', '')}-cert-v01@openssh.com`;
const optionFields = (options: Record.ReadonlyRecord<string, string>) => Array.sortWith(Record.toEntries(options), ([name]) => name, String.Order).flatMap(([name, value]) => [name, value === '' ? '' : [value]]);

const parseCertificate = ({ keyData, comment }: { readonly keyData: Uint8Array; readonly comment?: string | undefined }) => {
    const reader = new SshReader(keyData);
    const typeName = reader.readString();
    const [keyType, fields] = Option.getOrThrow(Array.findFirst(Record.toEntries(KEY_FIELDS), ([type]) => certificateType(type) === typeName));
    reader.readMpInt();
    const start = reader.getOffset();
    Array.makeBy(fields, () => reader.readMpInt());
    const parts = {
        publicKey: new SshKey({ type: keyType, data: Bytes.concat([Wire.pack([keyType]), keyData.subarray(start, reader.getOffset())]) }),
        serial: reader.readUint64(),
        type: reader.readUint32() === roles.user.code ? ('user' as const) : ('host' as const),
        keyId: reader.readString(),
        principals: readGroup(reader, (group) => group.readString()),
        validAfter: fromEpochSeconds(reader.readUint64()),
        validBefore: fromEpochSeconds(reader.readUint64()),
        criticalOptions: Record.fromEntries(readGroup(reader, readOption)),
        extensions: Record.fromEntries(readGroup(reader, readOption)),
    };
    reader.readMpInt();
    const authority = reader.readMpInt();
    return new SshCertificate({ ...parts, authority: new SshKey({ type: new SshReader(authority).readString(), data: authority }), signedData: keyData.subarray(0, reader.getOffset()), signature: reader.readMpInt(), ...(comment !== undefined && { comment }) });
};

const readGroup = <A>(reader: SshReader, readItem: (group: SshReader) => A) => Array.unfold(new SshReader(reader.readMpInt()), (group) => (group.remaining() === 0 ? Option.none() : Option.some([readItem(group), group] as const)));
const readOption = (reader: SshReader) => [reader.readString(), reader.readUint32() === 0 ? '' : reader.readString()] as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SshCertificate };
