import { AlgorithmRegistry, getCrypto, parsePublicKey, parseSignature, serializePublicKey, SshPrivateKey, SshPublicKey, SshReader } from '@peculiar/ssh';
import { Array, Bytes, Data, DateTime, Duration, Effect, Option, Order, Record, Redacted, String } from 'effect';
import { Mac, SecureRandom } from 'effect/crypto';
import { SshError } from '#/errors';
import { Wire } from '#/wire';

// --- [VALUES] --------------------------------------------------------------------------

const FOREVER = 0xff_ff_ff_ff_ff_ff_ff_ffn;
const ROLE = { user: 1, host: 2 } as const;
const permits: Record.ReadonlyRecord<string, string> = { 'permit-X11-forwarding': '', 'permit-agent-forwarding': '', 'permit-port-forwarding': '', 'permit-pty': '', 'permit-user-rc': '' };
const printable = /^[^\p{Cc}\p{Cs}\u{2028}\u{2029}]+$/v;

// --- [TYPES] ---------------------------------------------------------------------------

class SshCertificate extends Data.Class<{
    readonly type: keyof typeof ROLE;
    readonly keyId: string;
    readonly serial: bigint;
    readonly principals: readonly string[];
    readonly validAfter: Option.Option<DateTime.Utc>;
    readonly validBefore: Option.Option<DateTime.Utc>;
    readonly publicKey: string;
    readonly signatureKey: string;
    readonly criticalOptions: Record.ReadonlyRecord<string, string>;
    readonly extensions: Record.ReadonlyRecord<string, string>;
    readonly signed: Uint8Array;
    readonly signature: Uint8Array;
}> {
    static readonly parse = (line: string) =>
        Effect.try({
            try: () => {
                const { type, keyData } = parsePublicKey(line);
                const reader = new SshReader(keyData);
                reader.readString();
                reader.readMpInt();
                const publicKey = serializePublicKey(AlgorithmRegistry.get(AlgorithmRegistry.certTypeToKeyType(type) ?? type).parsePublicKey(reader));
                const fields = {
                    publicKey,
                    serial: reader.readUint64(),
                    type: reader.readUint32() === ROLE.user ? ('user' as const) : ('host' as const),
                    keyId: reader.readString(),
                    principals: unpack(reader, (group) => group.readString()),
                    validAfter: instant(reader.readUint64()),
                    validBefore: instant(reader.readUint64()),
                    criticalOptions: Record.fromEntries(unpack(reader, option)),
                    extensions: Record.fromEntries(unpack(reader, option)),
                };
                reader.readMpInt();
                const authority = reader.readMpInt();
                return new SshCertificate({ ...fields, signatureKey: publicLine(authority), signed: keyData.subarray(0, reader.getOffset()), signature: reader.readMpInt() });
            },
            catch: failure('invalid certificate'),
        });

    static readonly issue = Effect.fn('SshCertificate.issue')(function* ({
        publicKey,
        caPrivateKey,
        keyId,
        principals,
        type = 'user',
        criticalOptions = {},
        extensions = type === 'user' ? permits : {},
        ...stated
    }: {
        readonly publicKey: string;
        readonly caPrivateKey: Redacted.Redacted<string>;
        readonly keyId: string;
        readonly principals: Array.NonEmptyReadonlyArray<string>;
        readonly type?: keyof typeof ROLE | undefined;
        readonly serial?: bigint | undefined;
        readonly validAfter?: DateTime.DateTime.Input | undefined;
        readonly validBefore?: DateTime.DateTime.Input | Duration.Duration | undefined;
        readonly criticalOptions?: Record.ReadonlyRecord<string, string> | undefined;
        readonly extensions?: Record.ReadonlyRecord<string, string> | undefined;
    }) {
        const entropy = new SshReader(yield* Effect.sync(() => SecureRandom.randomBytesUnsafe(40)));
        const nonce = entropy.readBytes(32);
        const { serial = entropy.readUint64(), validBefore = Duration.hours(8) } = stated;
        const from = yield* moment(stated.validAfter, 'invalid validAfter');
        const after = epoch(from);
        const before = yield* Duration.isDuration(validBefore) ? Effect.succeed(Duration.isFinite(validBefore) ? from.pipe(DateTime.addDuration(validBefore), epoch) : FOREVER) : Effect.map(moment(validBefore, 'invalid validBefore'), epoch);
        const refusals = [
            [printable.test(keyId), 'invalid keyId'],
            [principals.every((principal) => printable.test(principal)), 'invalid principal'],
            [Record.toEntries({ ...criticalOptions, ...extensions }).every(([name, value]) => printable.test(name) && !value.includes('\0')), 'invalid certificate option'],
            [serial >= 0n && serial <= FOREVER, 'serial out of uint64 range'],
            [after >= 0n && before > after, 'validity must start after 1970 and end after it starts'],
        ] as const;
        yield* Option.match(
            Array.findFirst(refusals, ([holds]) => !holds),
            { onNone: () => Effect.void, onSome: ([, detail]) => failure(detail)() },
        );
        const { type: keyType, keyData: subject } = (yield* attempt('invalid subject public key', () => SshPublicKey.fromSSH(publicKey))).getBlob();
        const authority = yield* attempt('invalid CA private key', () => SshPrivateKey.fromSSH(Redacted.value(caPrivateKey)));
        const { keyData } = (yield* attempt('CA public key derivation', () => authority.getPublicKey())).getBlob();
        const algorithm = AlgorithmRegistry.get(authority.keyType);
        const signed = Wire.pack([AlgorithmRegistry.get(keyType).getCertificateType(), nonce, { raw: subject.subarray(Wire.pack([keyType]).length) }, serial, ROLE[type], keyId, principals, after, before, optionFields(criticalOptions), optionFields(extensions), '', keyData]);
        const signature = yield* attempt('certificate signing', () => algorithm.sign({ privateKey: authority.toWebCrypto(), data: signed, crypto: getCrypto() }));
        return yield* SshCertificate.parse(print(signed, algorithm.encodeSignature({ signature, algo: algorithm.getSignatureAlgo() })));
    });

    override toString() {
        return print(this.signed, this.signature);
    }

    readonly verify = Effect.fn('SshCertificate.verify')(
        { self: this },
        function* (
            this: SshCertificate,
            {
                caPublicKey,
                type = this.type,
                principal,
                allowWildcardPrincipal = false,
                knownCriticalOptions = [],
                at,
            }: { readonly caPublicKey: string; readonly type?: keyof typeof ROLE | undefined; readonly principal?: string | undefined; readonly allowWildcardPrincipal?: boolean | undefined; readonly knownCriticalOptions?: readonly string[] | undefined; readonly at?: DateTime.DateTime.Input | undefined },
        ) {
            const now = yield* moment(at, 'invalid verification time');
            const authority = yield* Effect.try({ try: () => parsePublicKey(caPublicKey), catch: failure('invalid CA public key') });
            const known = new Set(knownCriticalOptions);
            const holds =
                Mac.timingSafeEqual(authority.keyData, parsePublicKey(this.signatureKey).keyData) &&
                Option.exists(this.validAfter, Order.isLessThanOrEqualTo(DateTime.Order)(now)) &&
                Option.match(this.validBefore, { onNone: () => true, onSome: Order.isGreaterThan(DateTime.Order)(now) }) &&
                this.type === type &&
                (principal === undefined || this.principals.includes(principal) || (allowWildcardPrincipal && this.principals.length === 0)) &&
                Record.keys(this.criticalOptions).every((name) => known.has(name));
            const algorithm = AlgorithmRegistry.get(parseSignature(this.signature).algorithm);
            const key = yield* attempt('certificate signature key', () => new SshPublicKey(parsePublicKey(this.signatureKey)).toWebCrypto());
            return holds && (yield* attempt('certificate verification', () => algorithm.verify({ publicKey: key, signature: algorithm.decodeSignature({ signature: this.signature }).signature, data: this.signed, crypto: getCrypto() })));
        },
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const failure = (detail: string) => SshError.from({ _tag: 'Protocol', detail }, 'ssh-certificate');
const attempt = <A>(detail: string, task: () => Promise<A>) => Effect.tryPromise({ try: task, catch: failure(detail) });
const moment = (input: DateTime.DateTime.Input | undefined, detail: string) => (input === undefined ? DateTime.now : Effect.mapError(Effect.fromOption(DateTime.make(input)), failure(detail)));
const epoch = (at: DateTime.DateTime) => BigInt(DateTime.toEpochSeconds(at));
const instant = (seconds: bigint) => DateTime.make(Number(seconds) * 1000).pipe(Option.map(DateTime.toUtc));
const publicLine = (keyData: Uint8Array) => `${new SshReader(keyData).readString()} ${keyData.toBase64()}`;
const print = (signed: Uint8Array, signature: Uint8Array) => publicLine(Bytes.concat([signed, Wire.pack([signature])]));
const option = (reader: SshReader) => [reader.readString(), reader.readUint32() === 0 ? '' : reader.readString()] as const;
const optionFields = (options: Record.ReadonlyRecord<string, string>) => Array.sortWith(Record.toEntries(options), ([name]) => name, String.Order).flatMap(([name, value]) => [name, value === '' ? '' : [value]]);
const unpack = <A>(reader: SshReader, read: (group: SshReader) => A) => Array.unfold(new SshReader(reader.readMpInt()), (group) => (group.remaining() === 0 ? Option.none() : Option.some([read(group), group] as const)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { SshCertificate };
