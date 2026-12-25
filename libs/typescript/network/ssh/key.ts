import { AlgorithmRegistry, getCrypto, parsePublicKey, SSH, SshCertificate, type SshDigestAlgorithm, SshPrivateKey, SshPublicKey, SshSignature } from '@peculiar/ssh';
import { run } from '@rasm/process/child/run';
import { Array, Bytes, Duration, Effect, Redacted, Result, Schema, String } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Host } from 'effect/net';
import { SshError } from '#/errors';
import { Wire } from '#/wire';

// --- [OPERATIONS] ----------------------------------------------------------------------

const line = /^[a-z][\-.0-9@a-z]+ [+\/0-9A-Za-z]+={0,2}(?: [^\s\p{Cc}\p{Cs}](?:[^\p{Cc}\p{Cs}\u{2028}\u{2029}]*[^\s\p{Cc}\p{Cs}])?)?$/v;
const isKey = (text: string) =>
    line.test(text) &&
    Result.match(
        Result.try(() => parsePublicKey(text)),
        { onFailure: () => false, onSuccess: ({ type, keyData }) => keyData.length > 4 + type.length },
    );

const attempt = <A>(detail: string, task: () => Promise<A>) => Effect.tryPromise({ try: task, catch: SshError.from({ _tag: 'Protocol', detail }, 'ssh-key') });

const ecdsaText = (d: string, publicBlob: Uint8Array) => {
    const scalar = Uint8Array.fromBase64(d, { alphabet: 'base64url' });
    const digits = scalar.subarray(scalar.findIndex((byte) => byte > 0));
    const check = { raw: SecureRandom.randomBytesUnsafe(4) };
    const section = Wire.pack([check, check, { raw: publicBlob }, Uint8Array.from((digits[0] ?? 0) > 0x7f ? [0, ...digits] : digits), '']);
    const padding = Uint8Array.from({ length: (8 - (section.length % 8)) % 8 }, (_, index) => index + 1);
    const body = Wire.pack([{ raw: new TextEncoder().encode('openssh-key-v1\0') }, 'none', 'none', '', 1, publicBlob, Bytes.concat([section, padding])]);
    return `-----BEGIN OPENSSH PRIVATE KEY-----\n${body.toBase64().replaceAll(/.{70}(?!$)/gv, '$&\n')}\n-----END OPENSSH PRIVATE KEY-----\n`;
};

// --- [TYPES] ---------------------------------------------------------------------------

const SshKey = Object.assign(Schema.String.check(Schema.makeFilter(isKey, { expected: 'OpenSSH public key' })), {
    fingerprint: Effect.fn('SshKey.fingerprint')(function* (publicKey: string, algorithm: SshDigestAlgorithm = 'sha256') {
        const blob = yield* Effect.try({ try: () => parsePublicKey(publicKey), catch: SshError.from({ _tag: 'Protocol', detail: 'invalid public key' }, 'ssh-key') });
        const key = AlgorithmRegistry.certTypeToKeyType(blob.type) === undefined ? new SshPublicKey(blob) : yield* attempt('invalid certificate', () => SshCertificate.fromSSH(publicKey).then((certificate) => certificate.publicKey));
        const digest = yield* attempt('key digest', () => key.thumbprint(algorithm));
        return `${algorithm.toUpperCase()}:${digest.toBase64({ omitPadding: true })}`;
    }),
    generate: Effect.fn('SshKey.generate')(function* (algorithm: 'ed25519' | 'ecdsa-p256' | 'ecdsa-p384' | 'ecdsa-p521' | { readonly name: 'rsa'; readonly modulusLength?: 2048 | 3072 | 4096 } = 'ed25519') {
        const pair = yield* attempt('key generation', () => SSH.createKeyPair(algorithm));
        const [{ kty, d = '' }, publicKey] = yield* attempt('key export', () => Promise.all([getCrypto().subtle.exportKey('jwk', pair.privateKey.toWebCrypto()), pair.publicKey.toSSH()]));
        const privateKey = yield* kty === 'EC' ? Effect.sync(() => ecdsaText(d, pair.publicKey.getBlob().keyData)) : attempt('key export', () => pair.privateKey.toSSH());
        return { privateKey: Redacted.make(privateKey), publicKey };
    }),
    sign: Effect.fn('SshKey.sign')(function* (privateKey: Redacted.Redacted<string>, data: Uint8Array, { namespace = 'file' }: { readonly namespace?: string | undefined } = {}) {
        const key = yield* attempt('invalid private key', () => SshPrivateKey.fromSSH(Redacted.value(privateKey)));
        const signature = yield* attempt('signing', () => SshSignature.sign(AlgorithmRegistry.get(key.keyType).getSignatureAlgo(), key, data, { format: 'ssh-signature', namespace }));
        return `${signature.toText()}\n`;
    }),
    verify: Effect.fn('SshKey.verify')(function* (publicKey: string, signature: string, data: Uint8Array, { namespace = 'file' }: { readonly namespace?: string | undefined } = {}) {
        const [key, stated] = yield* Effect.try({ try: () => [new SshPublicKey(parsePublicKey(publicKey)), SshSignature.fromText(signature)] as const, catch: SshError.from({ _tag: 'Protocol', detail: 'invalid public key or signature' }, 'ssh-key') });
        return stated.namespace === namespace && stated.publicKey?.keyType === key.keyType && (yield* attempt('signature verification', () => stated.verify(data, key)));
    }),
    scan: Effect.fn('SshKey.scan')(function* (host: string, { port = 22, types = [], timeout = Duration.infinity }: { readonly port?: number | undefined; readonly types?: readonly ('ed25519' | 'ecdsa' | 'rsa' | 'ed25519-sk' | 'ecdsa-sk')[] | undefined; readonly timeout?: Duration.Input | undefined } = {}) {
        const target = yield* Effect.mapError(Effect.fromResult(Host.hostPortFromInput({ host, port })), SshError.from({ _tag: 'Protocol', detail: 'invalid host or port' }, host));
        const limit = Duration.fromInputUnsafe(timeout);
        const { stdout, stderr } = yield* run(['ssh-keyscan', '-q', '-p', `${target.port}`, ...(types.length > 0 ? ['-t', Array.dedupe(types).join(',')] : []), ...(Duration.isFinite(limit) ? ['-T', `${Math.max(1, Math.ceil(Duration.toSeconds(limit)))}`] : []), '--', Host.formatHost(target.host)], {
            within: limit,
        }).pipe(Effect.catchTags({ ExitError: (exit) => SshError.of({ _tag: 'Unreachable', output: exit.stderr.trim() }, host, exit), TimeoutError: SshError.from({ _tag: 'Unreachable' }, host) }));
        const keys = Array.filterMap(String.split(stdout, '\n'), (row) => Result.liftPredicate(row.trim().split(/\s+/v).slice(1).join(' '), isKey, () => undefined));
        return Array.isArrayNonEmpty(keys) ? keys : yield* SshError.of({ _tag: 'Unreachable', output: stderr.trim() === '' ? 'no host keys returned' : stderr.trim() }, host);
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SshKey };
