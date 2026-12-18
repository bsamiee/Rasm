import { Buffer } from 'node:buffer';
import { hash } from 'node:crypto';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { run } from '@rasm/process/child/run';
import { SshKey } from '@rasm/ssh/key';
import { Array, DateTime, Duration, Effect, FileSystem, Option, Path, Record, Result, Schema, String, Struct } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const issuedAt = DateTime.makeUnsafe('2026-01-02T03:04:05Z');

// --- [OPERATIONS] ----------------------------------------------------------------------

const fingerprinted = (file: string) => Effect.map(run(['ssh-keygen', '-lf', file, '-E', 'sha256']), ({ stdout }) => stdout.trim().split(' ')[1]);

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true, concurrent: true })('SshKey', (keys) => {
    keys.effect(
        'accepts one OpenSSH public key line of each key type with or without a comment, and refuses a line OpenSSH cannot read as one key',
        Effect.fnUntraced(function* () {
            const [ed25519, ecdsa, rsa] = yield* Effect.all([SshKey.generate('ed25519'), SshKey.generate('ecdsa-p256'), SshKey.generate({ name: 'rsa', modulusLength: 2048 })], { concurrency: 'unbounded' });
            const decided = Record.map(
                {
                    accepted: [ed25519.publicKey, `${ed25519.publicKey} alice@host`, ecdsa.publicKey, rsa.publicKey, 'sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIO3t68o5H+1oR9p4H8dX7Y7b3F3A8s0y2S0t4m8Y8P8pAAAABHNzaDo= hardware@key'],
                    refused: ['', 'not-a-key', `${ed25519.publicKey}\nextra`, `${ed25519.publicKey} bad\tcomment`, 'ssh-ed25519 AAAA', 'ssh-ed25519 !!invalid!!'],
                },
                Array.map((line) => Result.isSuccess(Schema.decodeResult(SshKey.PublicKey)(line))),
            );
            assert.deepStrictEqual(decided, { accepted: [true, true, true, true, true], refused: [false, false, false, false, false, false] });
        }),
    );

    keys.effect(
        'fingerprints a public key and a certificate as ssh-keygen does in SHA-256, and a key in SHA-512 of its wire bytes, with and without Web Crypto',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const [folder, authority, subject] = yield* Effect.all([fs.makeTempDirectoryScoped(), SshKey.generate('ed25519'), SshKey.generate('ed25519')], { concurrency: 'unbounded' });
            const certificate = yield* SshKey.issueCertificate({ publicKey: subject.publicKey, caPrivateKey: authority.privateKey, keyId: 'fingerprinted', principals: ['root'], type: 'user', validAfter: issuedAt, validFor: Duration.hours(1) });
            const key = path.join(folder, 'subject.pub');
            const certified = path.join(folder, 'subject-cert.pub');
            yield* Effect.all([fs.writeFileString(key, `${subject.publicKey}\n`), fs.writeFileString(certified, `${certificate}\n`)]);
            const expected = [yield* fingerprinted(key), yield* fingerprinted(certified), `SHA512:${hash('sha512', Buffer.from(subject.publicKey.split(' ')[1] ?? '', 'base64'), 'buffer').toBase64({ omitPadding: true })}`];
            const fingerprints = Effect.all([SshKey.fingerprint(subject.publicKey, 'sha256'), SshKey.fingerprint(certificate, 'sha256'), SshKey.fingerprint(subject.publicKey, 'sha512')]);
            assert.deepStrictEqual([yield* fingerprints, yield* Effect.provide(fingerprints, Digest.layerWebCrypto)], [expected, expected]);
        }),
    );

    keys.effect(
        'issues a user certificate ssh-keygen lists with its key id, serial, principals, validity, critical options, and extensions, and parses the same fields back',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const [folder, authority, subject] = yield* Effect.all([fs.makeTempDirectoryScoped(), SshKey.generate('ed25519'), SshKey.generate('ed25519')], { concurrency: 'unbounded' });
            const certificate = yield* SshKey.issueCertificate({
                publicKey: subject.publicKey,
                caPrivateKey: authority.privateKey,
                keyId: 'deploy',
                principals: ['root', 'deploy'],
                type: 'user',
                serial: 42n,
                validAfter: issuedAt,
                validFor: Duration.hours(1),
                criticalOptions: { 'force-command': '/usr/bin/true' },
                extensions: { 'permit-pty': '' },
            });
            const file = path.join(folder, 'subject-cert.pub');
            yield* fs.writeFileString(file, `${certificate}\n`);
            const lines = yield* Effect.map(run(['ssh-keygen', '-L', '-f', file], { env: { TZ: 'UTC' }, extendEnv: true }), ({ stdout }) => stdout.split('\n').map(String.trim));
            const parsed = yield* SshKey.parseCertificate(certificate);
            assert.deepStrictEqual(
                {
                    missing: Array.difference(['Type: ssh-ed25519-cert-v01@openssh.com user certificate', 'Key ID: "deploy"', 'Serial: 42', 'Valid: from 2026-01-02T03:04:05 to 2026-01-02T04:04:05', 'root', 'deploy', 'force-command /usr/bin/true', 'permit-pty'], lines),
                    parsed: Struct.pick(parsed, ['type', 'keyId', 'serial', 'principals', 'criticalOptions', 'extensions', 'validAfter', 'validBefore', 'signatureKey']),
                },
                {
                    missing: [],
                    parsed: {
                        type: 'user',
                        keyId: 'deploy',
                        serial: 42n,
                        principals: ['root', 'deploy'],
                        criticalOptions: { 'force-command': '/usr/bin/true' },
                        extensions: { 'permit-pty': '' },
                        validAfter: Option.some(issuedAt),
                        validBefore: Option.some(DateTime.makeUnsafe('2026-01-02T04:04:05Z')),
                        signatureKey: authority.publicKey,
                    },
                },
            );
        }),
    );

    keys.effect.each([
        { label: 'its own authority, principal, type, and a time inside its validity', type: 'user', changes: {}, verified: true },
        { label: 'a critical option the verifier does not know', type: 'user', changes: { knownCriticalOptions: [] }, verified: false },
        { label: 'another authority', type: 'user', changes: { other: true }, verified: false },
        { label: 'a principal it does not name', type: 'user', changes: { principal: 'other' }, verified: false },
        { label: 'the other certificate type', type: 'user', changes: { type: 'host' }, verified: false },
        { label: 'a time at its end', type: 'user', changes: { at: DateTime.add(issuedAt, { hours: 1 }) }, verified: false },
        { label: 'a time one second before its start', type: 'user', changes: { at: DateTime.subtract(issuedAt, { seconds: 1 }) }, verified: false },
        { label: 'one changed signature byte', type: 'user', changes: { tampered: true }, verified: false },
        { label: 'its own authority, principal, and type', type: 'host', changes: {}, verified: true },
        { label: 'the other certificate type', type: 'host', changes: { type: 'user' }, verified: false },
    ] as const)(
        'verifies a $type certificate checked against $label as $verified',
        Effect.fnUntraced(function* ({ type, changes, verified }) {
            const [authority, other, subject] = yield* Effect.all([SshKey.generate('ed25519'), SshKey.generate('ed25519'), SshKey.generate('ed25519')], { concurrency: 'unbounded' });
            const certificate = yield* SshKey.issueCertificate({ publicKey: subject.publicKey, caPrivateKey: authority.privateKey, keyId: 'verified', principals: ['root'], type, validAfter: issuedAt, validFor: Duration.hours(1), ...(type === 'user' && { criticalOptions: { 'force-command': '/usr/bin/true' } }) });
            const [kind, body = ''] = certificate.split(' ');
            const checked = 'tampered' in changes ? `${kind} ${body.slice(0, -4)}${body.at(-4) === 'A' ? 'B' : 'A'}${body.slice(-3)}` : certificate;
            assert.strictEqual(
                yield* SshKey.verifyCertificate(checked, {
                    caPublicKey: 'other' in changes ? other.publicKey : authority.publicKey,
                    principal: 'principal' in changes ? changes.principal : 'root',
                    type: 'type' in changes ? changes.type : type,
                    knownCriticalOptions: 'knownCriticalOptions' in changes ? changes.knownCriticalOptions : ['force-command'],
                    at: 'at' in changes ? changes.at : DateTime.add(issuedAt, { minutes: 30 }),
                }),
                verified,
            );
        }),
    );

    keys.effect(
        'refuses to issue a certificate given both an end and a validity length',
        Effect.fnUntraced(function* () {
            const [authority, subject] = yield* Effect.all([SshKey.generate('ed25519'), SshKey.generate('ed25519')], { concurrency: 'unbounded' });
            const refused = yield* Effect.flip(SshKey.issueCertificate({ publicKey: subject.publicKey, caPrivateKey: authority.privateKey, keyId: 'conflict', principals: ['root'], validAfter: issuedAt, validBefore: DateTime.add(issuedAt, { hours: 1 }), validFor: Duration.hours(1) }));
            assert.strictEqual(refused.reason._tag, 'Protocol');
        }),
    );
});
