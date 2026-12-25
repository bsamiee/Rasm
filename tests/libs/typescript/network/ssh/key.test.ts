import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { runProcess } from '@rasm/process/run';
import { SshCertificate } from '@rasm/ssh/certificate';
import { SshKey } from '@rasm/ssh/key';
import { Array, DateTime, Duration, Effect, FileSystem, Option, Path, Record, Redacted, Result, Schema, Stream, String, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { ChildProcess } from 'effect/process';

// --- [OPERATIONS] ----------------------------------------------------------------------

const writeLine = Effect.fnUntraced(function* (line: SshKey | SshCertificate) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const file = path.join(yield* fs.makeTempDirectoryScoped(), 'key.pub');
    return yield* Effect.as(fs.writeFileString(file, `${line.toString()}\n`), file);
});

// --- [FIXTURES] ------------------------------------------------------------------------

const issuedAt = DateTime.makeUnsafe('2026-01-02T03:04:05Z');
const pairs = Effect.all({ authority: SshKey.generate('ed25519'), other: SshKey.generate('ed25519'), subject: SshKey.generate('ed25519') }, { concurrency: 'unbounded' });
const hardware = 'sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIO3t68o5H+1oR9p4H8dX7Y7b3F3A8s0y2S0t4m8Y8P8pAAAABHNzaDo=';
const forced = { 'force-command': '/usr/bin/true' };

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true, concurrent: true })('SshKey', (keys) => {
    keys.effect(
        'accepts one OpenSSH public key line of each key type with or without a comment, and refuses a line OpenSSH cannot read as one key',
        Effect.fnUntraced(function* () {
            const [ed25519, ecdsa, rsa] = yield* Effect.all([SshKey.generate('ed25519'), SshKey.generate('ecdsa-p256'), SshKey.generate({ name: 'rsa', modulusLength: 2048 })], { concurrency: 'unbounded' });
            const decided = Record.map(
                {
                    accepted: [ed25519.publicKey.toString(), `${ed25519.publicKey.toString()} alice@host`, ecdsa.publicKey.toString(), rsa.publicKey.toString(), `${hardware} hardware@key`],
                    refused: ['', 'not-a-key', `${ed25519.publicKey.toString()}\nextra`, `${ed25519.publicKey.toString()} bad\tcomment`, 'ssh-ed25519 AAAA', 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5', 'ssh-ed25519 !!invalid!!'],
                },
                Array.map((line) => Result.match(Schema.decodeResult(SshKey.Line)(line), { onFailure: () => 'refused', onSuccess: (key) => (key.toString() === line ? 'kept' : key.toString()) })),
            );
            assert.deepStrictEqual(decided, { accepted: Array.replicate('kept', 5), refused: Array.replicate('refused', 7) });
        }),
    );

    keys.effect(
        'fingerprints a public key, and the key a certificate holds, as ssh-keygen does',
        Effect.fnUntraced(function* () {
            const { authority, subject } = yield* pairs;
            const certificate = yield* SshCertificate.issue(subject.publicKey, { authority: authority.privateKey, keyId: 'fingerprinted', principals: ['root'] });
            const cases = [
                { subjectKey: subject.publicKey, key: subject.publicKey, algorithm: 'sha256' },
                { subjectKey: subject.publicKey, key: subject.publicKey, algorithm: 'sha512' },
                { subjectKey: certificate, key: certificate.publicKey, algorithm: 'sha256' },
            ] as const;
            const theirs = yield* Effect.forEach(cases, ({ subjectKey, algorithm }) => Effect.flatMap(writeLine(subjectKey), (file) => Effect.map(runProcess(['ssh-keygen', '-lf', file, '-E', algorithm]), ({ stdout }) => stdout.split(' ')[1])));
            assert.deepStrictEqual(yield* Effect.forEach(cases, ({ key, algorithm }) => key.fingerprint(algorithm)), theirs);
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
                    return (yield* runProcess(['ssh-keygen', '-y', '-P', '', '-f', file])).stdout.trim();
                }),
                { concurrency: 4 },
            );
            assert.deepStrictEqual(
                derived,
                generated.map(({ publicKey }) => publicKey.toString()),
            );
        }),
    );

    keys.effect.each([{ algorithm: 'ed25519' }, { algorithm: 'ecdsa-p256' }, { algorithm: { name: 'rsa', modulusLength: 2048 } }] as const)(
        'signs data under an $algorithm key that ssh-keygen verifies, and verifies what ssh-keygen signs for the namespace and data it signed alone',
        Effect.fnUntraced(function* ({ algorithm }) {
            const [fs, path, { privateKey, publicKey }] = yield* Effect.all([FileSystem.FileSystem, Path.Path, SshKey.generate(algorithm)]);
            const folder = yield* fs.makeTempDirectoryScoped();
            const pathOf = (name: string) => path.join(folder, name);
            const data = new TextEncoder().encode('release 1.0\n');
            yield* Effect.all([
                fs.writeFileString(pathOf('key'), Redacted.value(privateKey), { mode: 0o600 }),
                fs.writeFileString(pathOf('signers'), `dev@example ${publicKey.toString()}\n`),
                fs.writeFile(pathOf('data'), data),
                Effect.flatMap(SshKey.sign(privateKey, data, { namespace: 'git' }), (signature) => fs.writeFileString(pathOf('ours'), signature)),
            ]);
            const read = yield* runProcess(ChildProcess.make('ssh-keygen', ['-Y', 'verify', '-f', pathOf('signers'), '-I', 'dev@example', '-n', 'git', '-s', pathOf('ours')], { stdin: Stream.make(data) }));
            yield* runProcess(['ssh-keygen', '-q', '-Y', 'sign', '-f', pathOf('key'), '-n', 'git', pathOf('data')]);
            const theirs = yield* fs.readFileString(pathOf('data.sig'));
            const other = yield* SshKey.generate(algorithm);
            const verified = yield* Effect.all([publicKey.verify(theirs, data, { namespace: 'git' }), publicKey.verify(theirs, data), publicKey.verify(theirs, data.subarray(1), { namespace: 'git' }), other.publicKey.verify(theirs, data, { namespace: 'git' })]);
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
            const issued = yield* SshCertificate.issue(subject.publicKey, { authority: authority.privateKey, keyId: 'deploy', principals: ['root', 'deploy'], serial: 42n, validAfter: issuedAt, validBefore: Duration.hours(1), criticalOptions: forced, extensions: { 'permit-pty': '' } });
            const file = yield* writeLine(issued);
            const lines = yield* Effect.map(runProcess(['ssh-keygen', '-L', '-f', file], { env: { TZ: 'UTC' } }), ({ stdout }) => stdout.split('\n').map(String.trim));
            assert.deepStrictEqual(
                {
                    missing: Array.difference(['Type: ssh-ed25519-cert-v01@openssh.com user certificate', 'Key ID: "deploy"', 'Serial: 42', 'Valid: from 2026-01-02T03:04:05 to 2026-01-02T04:04:05', 'root', 'deploy', 'force-command /usr/bin/true', 'permit-pty'], lines),
                    parsed: Struct.pick(yield* Schema.decodeEffect(SshCertificate.Line)(issued.toString()), ['type', 'keyId', 'serial', 'principals', 'criticalOptions', 'extensions', 'validAfter', 'validBefore', 'publicKey', 'authority']),
                },
                {
                    missing: [],
                    parsed: {
                        type: 'user',
                        keyId: 'deploy',
                        serial: 42n,
                        principals: ['root', 'deploy'],
                        criticalOptions: forced,
                        extensions: { 'permit-pty': '' },
                        validAfter: Option.some(issuedAt),
                        validBefore: Option.some(DateTime.makeUnsafe('2026-01-02T04:04:05Z')),
                        publicKey: subject.publicKey,
                        authority: authority.publicKey,
                    },
                },
            );
        }),
    );

    certificates.effect.each([{ algorithm: 'ecdsa-p521' }, { algorithm: { name: 'rsa', modulusLength: 2048 } }, { algorithm: 'hardware' }] as const)(
        'issues a certificate for an $algorithm key that ssh-keygen lists with the fingerprint of that key, and reads the key back',
        Effect.fnUntraced(function* ({ algorithm }) {
            const { authority } = yield* pairs;
            const key = yield* algorithm === 'hardware' ? Schema.decodeEffect(SshKey.Line)(hardware) : Effect.map(SshKey.generate(algorithm), Struct.get('publicKey'));
            const issued = yield* SshCertificate.issue(key, { authority: authority.privateKey, keyId: 'typed', principals: ['root'] });
            const [listed, alone] = yield* Effect.all([Effect.flatMap(writeLine(issued), (file) => runProcess(['ssh-keygen', '-L', '-f', file])), Effect.flatMap(writeLine(key), (file) => runProcess(['ssh-keygen', '-l', '-E', 'sha256', '-f', file]))]);
            const { publicKey } = yield* Schema.decodeEffect(SshCertificate.Line)(issued.toString());
            assert.include(listed.stdout.split(/\s+/v), alone.stdout.split(' ')[1]);
            assert.deepStrictEqual([publicKey, yield* issued.verify(authority.publicKey, { principal: 'root' })], [key, true]);
        }),
    );

    certificates.effect(
        'reads the certificate ssh-keygen signs for an RSA host key without an end, verifies it under its RSA authority, and writes its line back with its comment',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const folder = yield* fs.makeTempDirectoryScoped();
            const authority = path.join(folder, 'authority');
            const host = path.join(folder, 'host');
            yield* Effect.forEach([authority, host], (file) => runProcess(['ssh-keygen', '-q', '-t', 'rsa', '-b', '2048', '-N', '', '-f', file]), { concurrency: 'unbounded' });
            yield* runProcess(['ssh-keygen', '-q', '-s', authority, '-I', 'web', '-h', '-n', 'web.example', '-z', '7', `${host}.pub`]);
            const [line, signer] = yield* Effect.all([fs.readFileString(`${host}-cert.pub`), fs.readFileString(`${authority}.pub`)]);
            const [certificate, caKey] = yield* Effect.all([Schema.decodeEffect(SshCertificate.Line)(line), Schema.decodeEffect(SshKey.Line)(signer.trim())]);
            assert.deepStrictEqual(
                [certificate.toString(), Struct.pick(certificate, ['type', 'keyId', 'serial', 'principals', 'validBefore']), yield* certificate.verify(caKey, { principal: 'web.example' })],
                [line.trim(), { type: 'host', keyId: 'web', serial: 7n, principals: ['web.example'], validBefore: Option.none() }, true],
            );
        }),
    );

    certificates.effect.each([
        { label: 'its own authority, principal, type, and a time inside its validity', type: 'user', changes: {}, verified: true },
        { label: 'a critical option the verifier does not know', type: 'user', changes: { knownCriticalOptions: [] }, verified: false },
        { label: 'another authority', type: 'user', changes: { other: true }, verified: false },
        { label: 'a principal it does not name', type: 'user', changes: { principal: 'other' }, verified: false },
        { label: 'the other certificate type', type: 'user', changes: { type: 'host' }, verified: false },
        { label: 'a time at its end', type: 'user', changes: { verifyTime: DateTime.add(issuedAt, { hours: 1 }) }, verified: false },
        { label: 'a time at its start', type: 'user', changes: { verifyTime: issuedAt }, verified: true },
        { label: 'a time one second before its start', type: 'user', changes: { verifyTime: DateTime.subtract(issuedAt, { seconds: 1 }) }, verified: false },
        { label: 'one changed signature byte', type: 'user', changes: { tampered: true }, verified: false },
        { label: 'its own authority, principal, and type', type: 'host', changes: {}, verified: true },
    ] as const)(
        'verifies a $type certificate checked against $label as $verified',
        Effect.fnUntraced(function* ({ type, changes, verified }) {
            const { authority, other, subject } = yield* pairs;
            const issued = yield* SshCertificate.issue(subject.publicKey, { authority: authority.privateKey, keyId: 'verified', principals: ['root'], type, validAfter: issuedAt, validBefore: Duration.hours(1), ...(type === 'user' && { criticalOptions: forced }) });
            const [kind, body = ''] = issued.toString().split(' ');
            const checked = 'tampered' in changes ? yield* Schema.decodeEffect(SshCertificate.Line)(`${kind} ${body.slice(0, -4)}${body.at(-4) === 'A' ? 'B' : 'A'}${body.slice(-3)}`) : issued;
            const policy = Struct.omit({ other: false, tampered: false, ...changes }, ['other', 'tampered']);
            assert.strictEqual(yield* checked.verify('other' in changes ? other.publicKey : authority.publicKey, { principal: 'root', type, knownCriticalOptions: ['force-command'], verifyTime: DateTime.add(issuedAt, { minutes: 30 }), ...policy }), verified);
        }),
    );

    certificates.effect(
        'takes the serial of a certificate from the random source its caller provides',
        Effect.fnUntraced(function* () {
            const { authority, subject } = yield* pairs;
            const { serial } = yield* SshCertificate.issue(subject.publicKey, { authority: authority.privateKey, keyId: 'seeded', principals: ['root'] }).pipe(
                Effect.provideService(
                    SecureRandom.SecureRandom,
                    SecureRandom.make((size) => new Uint8Array(size).fill(7)),
                ),
            );
            assert.strictEqual(serial, 0x07_07_07_07_07_07_07_07n);
        }),
    );

    certificates.effect.each([
        { label: 'a validity that ends as it starts', issueOptions: { validBefore: issuedAt }, detail: 'validity must start after 1970 and end after it starts' },
        { label: 'a serial past 64 bits', issueOptions: { serial: 2n ** 64n }, detail: 'serial out of uint64 range' },
        { label: 'a key id holding a line break', issueOptions: { keyId: 'a\nb' }, detail: 'invalid keyId' },
    ])(
        'refuses to issue a certificate with $label',
        Effect.fnUntraced(function* ({ issueOptions, detail }) {
            const { authority, subject } = yield* pairs;
            const refused = yield* Effect.flip(SshCertificate.issue(subject.publicKey, { authority: authority.privateKey, keyId: 'refused', principals: ['root'], validAfter: issuedAt, ...issueOptions }));
            assert.deepStrictEqual(refused.reason, { _tag: 'Protocol', detail });
        }),
    );
});
