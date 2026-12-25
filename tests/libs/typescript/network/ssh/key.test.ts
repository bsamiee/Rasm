import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { run } from '@rasm/process/child/run';
import { SshCertificate } from '@rasm/ssh/certificate';
import { SshKey } from '@rasm/ssh/key';
import { Array, DateTime, Duration, Effect, FileSystem, Option, Path, Record, Redacted, Result, Schema, Stream, String, Struct } from 'effect';
import { ChildProcess } from 'effect/process';

// --- [OPERATIONS] ----------------------------------------------------------------------

const written = Effect.fnUntraced(function* (line: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const file = path.join(yield* fs.makeTempDirectoryScoped(), 'key.pub');
    return yield* Effect.as(fs.writeFileString(file, `${line}\n`), file);
});

// --- [FIXTURES] ------------------------------------------------------------------------

const issuedAt = DateTime.makeUnsafe('2026-01-02T03:04:05Z');
const pairs = Effect.all({ authority: SshKey.generate('ed25519'), other: SshKey.generate('ed25519'), subject: SshKey.generate('ed25519') }, { concurrency: 'unbounded' });
const forced = { 'force-command': '/usr/bin/true' };

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true, concurrent: true })('SshKey', (keys) => {
    keys.effect(
        'accepts one OpenSSH public key line of each key type with or without a comment, and refuses a line OpenSSH cannot read as one key',
        Effect.fnUntraced(function* () {
            const [ed25519, ecdsa, rsa] = yield* Effect.all([SshKey.generate('ed25519'), SshKey.generate('ecdsa-p256'), SshKey.generate({ name: 'rsa', modulusLength: 2048 })], { concurrency: 'unbounded' });
            const decided = Record.map(
                {
                    accepted: [ed25519.publicKey, `${ed25519.publicKey} alice@host`, ecdsa.publicKey, rsa.publicKey, 'sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIO3t68o5H+1oR9p4H8dX7Y7b3F3A8s0y2S0t4m8Y8P8pAAAABHNzaDo= hardware@key'],
                    refused: ['', 'not-a-key', `${ed25519.publicKey}\nextra`, `${ed25519.publicKey} bad\tcomment`, 'ssh-ed25519 AAAA', 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5', 'ssh-ed25519 !!invalid!!'],
                },
                Array.map((line) => Result.isSuccess(Schema.decodeResult(SshKey)(line))),
            );
            assert.deepStrictEqual(decided, { accepted: Array.replicate(true, 5), refused: Array.replicate(false, 7) });
        }),
    );

    keys.effect(
        'fingerprints a public key and a certificate as ssh-keygen does',
        Effect.fnUntraced(function* () {
            const { authority, subject } = yield* pairs;
            const certificate = yield* SshCertificate.issue({ publicKey: subject.publicKey, caPrivateKey: authority.privateKey, keyId: 'fingerprinted', principals: ['root'] });
            const lines = [
                [subject.publicKey, 'sha256'],
                [subject.publicKey, 'sha512'],
                [certificate.toString(), 'sha256'],
            ] as const;
            assert.deepStrictEqual(yield* Effect.forEach(lines, ([line, algorithm]) => SshKey.fingerprint(line, algorithm)), yield* Effect.forEach(lines, ([line, algorithm]) => Effect.flatMap(written(line), (file) => Effect.map(run(['ssh-keygen', '-lf', file, '-E', algorithm]), ({ stdout }) => stdout.split(' ')[1]))));
        }),
    );

    keys.effect.each([{ algorithm: 'ed25519' }, { algorithm: 'ecdsa-p256' }, { algorithm: 'ecdsa-p384' }, { algorithm: 'ecdsa-p521' }, { algorithm: { name: 'rsa', modulusLength: 2048 } }] as const)(
        'generates $algorithm private keys ssh-keygen derives the same public key from, whatever their leading bits',
        Effect.fnUntraced(function* ({ algorithm }) {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const folder = yield* fs.makeTempDirectoryScoped();
            const generated = yield* Effect.replicateEffect(SshKey.generate(algorithm), 16, { concurrency: 4 });
            const derived = yield* Effect.forEach(
                generated,
                Effect.fnUntraced(function* ({ privateKey }, index) {
                    const file = path.join(folder, `${index}`);
                    yield* fs.writeFileString(file, Redacted.value(privateKey), { mode: 0o600 });
                    return (yield* run(['ssh-keygen', '-y', '-P', '', '-f', file])).stdout.trim();
                }),
                { concurrency: 4 },
            );
            assert.deepStrictEqual(derived, Array.map(generated, Struct.get('publicKey')));
        }),
    );

    keys.effect.each([{ algorithm: 'ed25519' }, { algorithm: 'ecdsa-p256' }, { algorithm: { name: 'rsa', modulusLength: 2048 } }] as const)(
        'signs data under an $algorithm key that ssh-keygen verifies, and verifies what ssh-keygen signs for the namespace and data it signed alone',
        Effect.fnUntraced(function* ({ algorithm }) {
            const [fs, path, { privateKey, publicKey }] = yield* Effect.all([FileSystem.FileSystem, Path.Path, SshKey.generate(algorithm)]);
            const folder = yield* fs.makeTempDirectoryScoped();
            const at = (name: string) => path.join(folder, name);
            const data = new TextEncoder().encode('release 1.0\n');
            yield* Effect.all([
                fs.writeFileString(at('key'), Redacted.value(privateKey), { mode: 0o600 }),
                fs.writeFileString(at('signers'), `dev@example ${publicKey}\n`),
                fs.writeFile(at('data'), data),
                Effect.flatMap(SshKey.sign(privateKey, data, { namespace: 'git' }), (signature) => fs.writeFileString(at('ours'), signature)),
            ]);
            const read = yield* run(ChildProcess.make('ssh-keygen', ['-Y', 'verify', '-f', at('signers'), '-I', 'dev@example', '-n', 'git', '-s', at('ours')], { stdin: Stream.make(data) }));
            yield* run(['ssh-keygen', '-q', '-Y', 'sign', '-f', at('key'), '-n', 'git', at('data')]);
            const theirs = yield* fs.readFileString(at('data.sig'));
            const other = yield* SshKey.generate(algorithm);
            const verified = yield* Effect.all([SshKey.verify(publicKey, theirs, data, { namespace: 'git' }), SshKey.verify(publicKey, theirs, data), SshKey.verify(publicKey, theirs, data.subarray(1), { namespace: 'git' }), SshKey.verify(other.publicKey, theirs, data, { namespace: 'git' })]);
            assert.include(read.stdout, 'Good "git" signature for dev@example');
            assert.deepStrictEqual(verified, [true, false, false, false]);
        }),
    );
});

it.layer(layer, { excludeTestServices: true, concurrent: true })('SshCertificate', (certificates) => {
    certificates.effect(
        'issues a user certificate ssh-keygen lists with its key id, serial, principals, validity, critical options, and extensions, and parses the same fields back',
        Effect.fnUntraced(function* () {
            const { authority, subject } = yield* pairs;
            const issued = yield* SshCertificate.issue({ publicKey: subject.publicKey, caPrivateKey: authority.privateKey, keyId: 'deploy', principals: ['root', 'deploy'], serial: 42n, validAfter: issuedAt, validBefore: Duration.hours(1), criticalOptions: forced, extensions: { 'permit-pty': '' } });
            const file = yield* written(issued.toString());
            const lines = yield* Effect.map(run(['ssh-keygen', '-L', '-f', file], { env: { TZ: 'UTC' }, extendEnv: true }), ({ stdout }) => stdout.split('\n').map(String.trim));
            assert.deepStrictEqual(
                {
                    missing: Array.difference(['Type: ssh-ed25519-cert-v01@openssh.com user certificate', 'Key ID: "deploy"', 'Serial: 42', 'Valid: from 2026-01-02T03:04:05 to 2026-01-02T04:04:05', 'root', 'deploy', 'force-command /usr/bin/true', 'permit-pty'], lines),
                    parsed: Struct.pick(yield* SshCertificate.parse(issued.toString()), ['type', 'keyId', 'serial', 'principals', 'criticalOptions', 'extensions', 'validAfter', 'validBefore', 'signatureKey']),
                },
                { missing: [], parsed: { type: 'user', keyId: 'deploy', serial: 42n, principals: ['root', 'deploy'], criticalOptions: forced, extensions: { 'permit-pty': '' }, validAfter: Option.some(issuedAt), validBefore: Option.some(DateTime.makeUnsafe('2026-01-02T04:04:05Z')), signatureKey: authority.publicKey } },
            );
        }),
    );

    certificates.effect(
        'reads the certificate ssh-keygen signs for an RSA host key without an end, and verifies it under its RSA authority',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const folder = yield* fs.makeTempDirectoryScoped();
            const authority = path.join(folder, 'authority');
            const host = path.join(folder, 'host');
            yield* Effect.forEach([authority, host], (file) => run(['ssh-keygen', '-q', '-t', 'rsa', '-b', '2048', '-N', '', '-f', file]), { concurrency: 'unbounded' });
            yield* run(['ssh-keygen', '-q', '-s', authority, '-I', 'web', '-h', '-n', 'web.example', '-z', '7', `${host}.pub`]);
            const [line, caPublicKey] = yield* Effect.all([fs.readFileString(`${host}-cert.pub`), fs.readFileString(`${authority}.pub`)]);
            const certificate = yield* SshCertificate.parse(line);
            assert.deepStrictEqual([Struct.pick(certificate, ['type', 'keyId', 'serial', 'principals', 'validBefore']), yield* certificate.verify({ caPublicKey, principal: 'web.example' })], [{ type: 'host', keyId: 'web', serial: 7n, principals: ['web.example'], validBefore: Option.none() }, true]);
        }),
    );

    certificates.effect.each([
        { label: 'its own authority, principal, type, and a time inside its validity', type: 'user', changes: {}, verified: true },
        { label: 'a critical option the verifier does not know', type: 'user', changes: { knownCriticalOptions: [] }, verified: false },
        { label: 'another authority', type: 'user', changes: { other: true }, verified: false },
        { label: 'a principal it does not name', type: 'user', changes: { principal: 'other' }, verified: false },
        { label: 'the other certificate type', type: 'user', changes: { type: 'host' }, verified: false },
        { label: 'a time at its end', type: 'user', changes: { at: DateTime.add(issuedAt, { hours: 1 }) }, verified: false },
        { label: 'a time at its start', type: 'user', changes: { at: issuedAt }, verified: true },
        { label: 'a time one second before its start', type: 'user', changes: { at: DateTime.subtract(issuedAt, { seconds: 1 }) }, verified: false },
        { label: 'one changed signature byte', type: 'user', changes: { tampered: true }, verified: false },
        { label: 'its own authority, principal, and type', type: 'host', changes: {}, verified: true },
    ] as const)(
        'verifies a $type certificate checked against $label as $verified',
        Effect.fnUntraced(function* ({ type, changes, verified }) {
            const { authority, other, subject } = yield* pairs;
            const issued = yield* SshCertificate.issue({ publicKey: subject.publicKey, caPrivateKey: authority.privateKey, keyId: 'verified', principals: ['root'], type, validAfter: issuedAt, validBefore: Duration.hours(1), ...(type === 'user' && { criticalOptions: forced }) });
            const [kind, body = ''] = issued.toString().split(' ');
            const checked = 'tampered' in changes ? yield* SshCertificate.parse(`${kind} ${body.slice(0, -4)}${body.at(-4) === 'A' ? 'B' : 'A'}${body.slice(-3)}`) : issued;
            const policy = Struct.omit({ other: false, tampered: false, ...changes }, ['other', 'tampered']);
            assert.strictEqual(yield* checked.verify({ caPublicKey: 'other' in changes ? other.publicKey : authority.publicKey, principal: 'root', type, knownCriticalOptions: ['force-command'], at: DateTime.add(issuedAt, { minutes: 30 }), ...policy }), verified);
        }),
    );

    certificates.effect.each([
        { label: 'a validity that ends as it starts', stated: { validBefore: issuedAt }, detail: 'validity must start after 1970 and end after it starts' },
        { label: 'a serial past 64 bits', stated: { serial: 2n ** 64n }, detail: 'serial out of uint64 range' },
        { label: 'a key id holding a line break', stated: { keyId: 'a\nb' }, detail: 'invalid keyId' },
    ])(
        'refuses to issue a certificate with $label',
        Effect.fnUntraced(function* ({ stated, detail }) {
            const { authority, subject } = yield* pairs;
            const refused = yield* Effect.flip(SshCertificate.issue({ publicKey: subject.publicKey, caPrivateKey: authority.privateKey, keyId: 'refused', principals: ['root'], validAfter: issuedAt, ...stated }));
            assert.deepStrictEqual(refused.reason, { _tag: 'Protocol', detail });
        }),
    );
});
