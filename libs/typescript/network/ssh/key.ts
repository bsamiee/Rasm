import { AlgorithmRegistry, getCrypto, parsePublicKey, SSH, type SshDigestAlgorithm, SshPrivateKey, SshPublicKey, SshSignature } from '@peculiar/ssh';
import { runProcess } from '@rasm/process/run';
import { Array, Bytes, Duration, Effect, Redacted, Schema, type SchemaAST, SchemaIssue, SchemaTransformation, String } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Host } from 'effect/net';
import { SshError } from '#/errors';
import { Wire } from '#/wire';

// --- [VALUES] --------------------------------------------------------------------------

const line = /^[a-z][\-.0-9@a-z]+ [+\/0-9A-Za-z]+={0,2}(?: [^\s\p{Cc}\p{Cs}](?:[^\p{Cc}\p{Cs}\u{2028}\u{2029}]*[^\s\p{Cc}\p{Cs}])?)?$/v;

// --- [TYPES] ---------------------------------------------------------------------------

class SshKey extends Schema.Class<SshKey, { readonly brand: unique symbol }>('SshKey')({ type: Schema.NonEmptyString, data: Schema.Uint8Array, comment: Schema.optionalKey(Schema.NonEmptyString) }) {
    static readonly Line: Schema.Codec<SshKey, string> = Schema.String.pipe(
        Schema.decodeTo(
            SshKey,
            SchemaTransformation.transformEffect<typeof SshKey.Encoded, string>({
                decode: (text, options) => Effect.map(parse(text, options), ({ type, keyData, comment }) => ({ type, data: keyData, ...(comment !== undefined && { comment }) })),
                encode: (key, options) => {
                    const text = format(key);
                    return Effect.as(parse(text, options), text);
                },
            }),
        ),
    );

    static readonly generate = Effect.fn('SshKey.generate')(function* (algorithm: 'ed25519' | 'ecdsa-p256' | 'ecdsa-p384' | 'ecdsa-p521' | { readonly name: 'rsa'; readonly modulusLength?: 2048 | 3072 | 4096 } = 'ed25519') {
        const pair = yield* attempt('key generation', () => SSH.createKeyPair(algorithm));
        const { type, keyData } = pair.publicKey.getBlob();
        const { kty, d = '' } = yield* attempt('key export', () => getCrypto().subtle.exportKey('jwk', pair.privateKey.toWebCrypto()));
        const privateKey = yield* kty === 'EC' ? Effect.sync(() => ecdsaText(d, keyData)) : attempt('key export', () => pair.privateKey.toSSH());
        return { privateKey: Redacted.make(privateKey), publicKey: new SshKey({ type, data: keyData }) };
    });

    static readonly scan = Effect.fn('SshKey.scan')(function* (
        host: string,
        { port = 22, types = [], timeout = Duration.infinity }: { readonly port?: number | undefined; readonly types?: readonly ('ed25519' | 'ecdsa' | 'rsa' | 'ed25519-sk' | 'ecdsa-sk')[] | undefined; readonly timeout?: Duration.Input | undefined } = {},
    ) {
        const target = yield* Effect.mapError(Effect.fromResult(Host.hostPortFromInput({ host, port })), SshError.from({ _tag: 'Protocol', detail: 'invalid host or port' }, host));
        const limit = Math.max(1, Math.ceil(Duration.toSeconds(timeout)));
        const { stdout, stderr } = yield* runProcess(['ssh-keyscan', '-q', '-p', `${target.port}`, ...(types.length > 0 ? ['-t', Array.dedupe(types).join(',')] : []), ...(Number.isFinite(limit) ? ['-T', `${limit}`] : []), '--', Host.formatHost(target.host)]).pipe(
            Effect.catchTag('ProcessError', (processError) => SshError.of({ _tag: 'Unreachable', output: processError.stderr.trim() }, host, processError)),
        );
        const keys = Array.filterMap(String.split(stdout, '\n'), (row) => decodeKey(row.trim().split(/\s+/v).slice(1).join(' ')));
        return Array.isArrayNonEmpty(keys) ? keys : yield* SshError.of({ _tag: 'Unreachable', output: stderr.trim() === '' ? 'no host keys returned' : stderr.trim() }, host);
    });

    static readonly sign = Effect.fn('SshKey.sign')(function* (privateKey: Redacted.Redacted<string>, data: Uint8Array, { namespace = 'file' }: { readonly namespace?: string | undefined } = {}) {
        const key = yield* attempt('invalid private key', () => SshPrivateKey.fromSSH(Redacted.value(privateKey)));
        const signature = yield* attempt('signing', () => SshSignature.sign(AlgorithmRegistry.get(key.keyType).getSignatureAlgo(), key, data, { format: 'ssh-signature', namespace }));
        return `${signature.toText()}\n`;
    });

    override toString() {
        return encodeKey(this);
    }

    fingerprint(algorithm: SshDigestAlgorithm = 'sha256') {
        return this.#use('key digest', (key) => key.thumbprint(algorithm)).pipe(
            Effect.map((digest) => `${algorithm.toUpperCase()}:${digest.toBase64({ omitPadding: true })}`),
            Effect.withSpan('SshKey.fingerprint'),
        );
    }

    verify(signature: string, data: Uint8Array, { namespace = 'file' }: { readonly namespace?: string | undefined } = {}) {
        return Effect.try({ try: () => SshSignature.fromText(signature), catch: SshError.from({ _tag: 'Protocol', detail: 'invalid signature' }, 'ssh-key') }).pipe(
            Effect.flatMap((parsedSignature) => (parsedSignature.namespace === namespace && parsedSignature.publicKey?.keyType === this.type ? this.#use('signature verification', (key) => parsedSignature.verify(data, key)) : Effect.succeed(false))),
            Effect.withSpan('SshKey.verify'),
        );
    }

    #use<A>(detail: string, task: (key: SshPublicKey) => Promise<A>) {
        return Effect.suspend(() => parse(format(this))).pipe(
            Effect.mapError(SshError.from({ _tag: 'Protocol', detail }, 'ssh-key')),
            Effect.flatMap((blob) => attempt(detail, () => task(new SshPublicKey(blob)))),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeKey = Schema.decodeResult(SshKey.Line);
const encodeKey = Schema.encodeSync(SshKey.Line);

const attempt = <A>(detail: string, task: () => Promise<A>) => Effect.tryPromise({ try: task, catch: SshError.from({ _tag: 'Protocol', detail }, 'ssh-key') });
const format = ({ type, data, comment }: typeof SshKey.Encoded) => [type, data.toBase64(), ...Array.fromNullishOr(comment)].join(' ');

const parse = (text: string, options?: SchemaAST.ParseOptions) => {
    const invalid = () => new SchemaIssue.InvalidValue({ expected: 'OpenSSH public key' }, text, options);
    return line.test(text) ? Effect.try({ try: () => parsePublicKey(text), catch: invalid }).pipe(Effect.filterOrFail(({ type, keyData }) => keyData.length > 4 + type.length && !type.includes('-cert-v'), invalid)) : Effect.fail(invalid());
};

const ecdsaText = (d: string, publicBlob: Uint8Array) => {
    const scalar = Uint8Array.fromBase64(d, { alphabet: 'base64url' });
    const digits = scalar.subarray(scalar.findIndex((byte) => byte > 0));
    const check = { raw: SecureRandom.randomBytesUnsafe(4) };
    const section = Wire.pack([check, check, { raw: publicBlob }, Uint8Array.from((digits[0] ?? 0) > 0x7f ? [0, ...digits] : digits), '']);
    const padding = Uint8Array.from({ length: (8 - (section.length % 8)) % 8 }, (_, index) => index + 1);
    const body = Wire.pack([{ raw: new TextEncoder().encode('openssh-key-v1\0') }, 'none', 'none', '', 1, publicBlob, Bytes.concat([section, padding])]);
    return `-----BEGIN OPENSSH PRIVATE KEY-----\n${body.toBase64().replaceAll(/.{70}(?!$)/gv, '$&\n')}\n-----END OPENSSH PRIVATE KEY-----\n`;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SshKey };
