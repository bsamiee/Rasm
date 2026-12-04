import { assert, it } from '@effect/vitest';
import { run } from '@rasm/process/run';
import { SshKey } from '@rasm/ssh/key';
import { DateTime, Duration, Effect, FileSystem, Option, Path, Redacted, Result, Schema } from 'effect';
import { Sshd } from '#/sshd';

// --- [CONSTANTS] -----------------------------------------------------------------------

const skPublicKey = 'sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIO3t68o5H+1oR9p4H8dX7Y7b3F3A8s0y2S0t4m8Y8P8pAAAABHNzaDo= hardware@key';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(Sshd.layer, { excludeTestServices: true, concurrent: true })('keys', (methods) => {
    methods.effect(
        'validates OpenSSH public keys including security keys and comments while rejecting malformed lines',
        Effect.fnUntraced(function* () {
            const [ed25519, ecdsa, rsa] = yield* Effect.all([SshKey.generate('ed25519'), SshKey.generate('ecdsa-p256'), SshKey.generate({ name: 'rsa', modulusLength: 2048 })], { concurrency: 'unbounded' });
            const decode = Schema.decodeResult(SshKey.PublicKey);
            for (const valid of [ed25519.publicKey, `${ed25519.publicKey} alice@host`, ecdsa.publicKey, rsa.publicKey, skPublicKey]) {
                assert.isTrue(Result.isSuccess(decode(valid)));
            }
            for (const invalid of ['', 'not-a-key', `${ed25519.publicKey}\nextra`, `${ed25519.publicKey} bad\tcomment`, 'ssh-ed25519 AAAA', 'ssh-ed25519 !!invalid!!']) {
                assert.isTrue(Result.isFailure(decode(invalid)));
            }
            assert.isTrue(Redacted.isRedacted(ed25519.privateKey));
            assert.isTrue(Redacted.value(ed25519.privateKey).includes('BEGIN OPENSSH PRIVATE KEY'));
        }),
    );

    methods.effect(
        'matches ssh-keygen -lf SHA-256 fingerprints for raw public keys and OpenSSH certificates',
        Effect.fnUntraced(function* () {
            const [sshd, fs] = yield* Effect.all([Sshd, FileSystem.FileSystem]);
            const rawCert = (yield* fs.readFileString(sshd.files.certificate)).trim();
            const [keyOutput, certOutput] = yield* Effect.all([run(['ssh-keygen', '-lf', `${sshd.files.client}.pub`, '-E', 'sha256']), run(['ssh-keygen', '-lf', sshd.files.certificate, '-E', 'sha256'])], { concurrency: 'unbounded' });
            const [, expectedKey] = keyOutput.stdout.trim().split(/\s+/u);
            const [, expectedCert] = certOutput.stdout.trim().split(/\s+/u);
            const clientPub = (yield* fs.readFileString(`${sshd.files.client}.pub`)).trim();
            assert.strictEqual(Result.getOrThrow(SshKey.fingerprint(clientPub, 'sha256')), expectedKey);
            assert.strictEqual(Result.getOrThrow(SshKey.fingerprint(rawCert, 'sha256')), expectedCert);
            assert.isTrue(Result.getOrThrow(SshKey.fingerprint(clientPub, 'sha512')).startsWith('SHA512:'));
        }),
    );

    methods.effect(
        'issues, parses, and verifies user and host certificates including critical options, validity windows, and CA checks',
        Effect.fnUntraced(function* () {
            const [ca, otherCa, subject] = yield* Effect.all([SshKey.generate('ed25519'), SshKey.generate('ed25519'), SshKey.generate('ed25519')], { concurrency: 'unbounded' });
            const issuedAt = yield* DateTime.now;
            const cert = yield* SshKey.issueCertificate({
                publicKey: subject.publicKey,
                caPrivateKey: ca.privateKey,
                keyId: 'deploy-key',
                principals: ['root', 'deploy'],
                type: 'user',
                serial: 42n,
                validAfter: issuedAt,
                validFor: Duration.hours(1),
                criticalOptions: { 'force-command': '/usr/bin/true' },
                extensions: { 'permit-pty': '' },
            });
            const parsed = yield* SshKey.parseCertificate(cert);
            assert.strictEqual(parsed.type, 'user');
            assert.strictEqual(parsed.keyId, 'deploy-key');
            assert.strictEqual(parsed.serial, 42n);
            assert.deepStrictEqual(parsed.principals, ['root', 'deploy']);
            assert.deepStrictEqual(parsed.criticalOptions, { 'force-command': '/usr/bin/true' });
            assert.deepStrictEqual(parsed.extensions, { 'permit-pty': '' });
            assert.isTrue(Option.isSome(parsed.validAfter));
            assert.isTrue(Option.isSome(parsed.validBefore));
            assert.strictEqual(parsed.signatureKey, ca.publicKey);
            const midpoint = DateTime.addDuration(issuedAt, Duration.minutes(30));
            const expired = DateTime.addDuration(issuedAt, Duration.hours(2));
            const tooEarly = DateTime.subtractDuration(issuedAt, Duration.minutes(5));
            assert.isTrue(yield* SshKey.verifyCertificate(cert, { caPublicKey: ca.publicKey, principal: 'root', type: 'user', knownCriticalOptions: ['force-command'], at: midpoint }));
            assert.isFalse(yield* SshKey.verifyCertificate(cert, { caPublicKey: ca.publicKey, principal: 'root', type: 'user', at: midpoint }));
            assert.isFalse(yield* SshKey.verifyCertificate(cert, { caPublicKey: otherCa.publicKey, principal: 'root', type: 'user', knownCriticalOptions: ['force-command'], at: midpoint }));
            assert.isFalse(yield* SshKey.verifyCertificate(cert, { caPublicKey: ca.publicKey, principal: 'other', type: 'user', knownCriticalOptions: ['force-command'], at: midpoint }));
            assert.isFalse(yield* SshKey.verifyCertificate(cert, { caPublicKey: ca.publicKey, principal: 'root', type: 'host', knownCriticalOptions: ['force-command'], at: midpoint }));
            assert.isFalse(yield* SshKey.verifyCertificate(cert, { caPublicKey: ca.publicKey, principal: 'root', type: 'user', knownCriticalOptions: ['force-command'], at: expired }));
            assert.isFalse(yield* SshKey.verifyCertificate(cert, { caPublicKey: ca.publicKey, principal: 'root', type: 'user', knownCriticalOptions: ['force-command'], at: tooEarly }));
        }),
    );

    methods.effect(
        'authenticates against live OpenSSH sshd with a user certificate issued by SshKey.issueCertificate',
        Effect.fnUntraced(function* () {
            const [sshd, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ ssh }, dir, userKey, caPem] = yield* Effect.all([sshd.client, fs.makeTempDirectoryScoped(), SshKey.generate('ed25519'), fs.readFileString(sshd.files.authority)]);
            const validAfter = DateTime.subtractDuration(yield* DateTime.now, Duration.minutes(5));
            const cert = yield* SshKey.issueCertificate({
                publicKey: userKey.publicKey,
                caPrivateKey: Redacted.make(caPem),
                keyId: 'live-sshd-user',
                principals: ['root'],
                type: 'user',
                validAfter,
                validFor: Duration.hours(1),
            });
            const keyPath = path.join(dir, 'user_ed25519');
            const certPath = path.join(dir, 'user_ed25519-cert.pub');
            yield* Effect.all([fs.writeFileString(keyPath, Redacted.value(userKey.privateKey), { mode: 0o600 }), fs.writeFileString(certPath, `${cert}\n`, { mode: 0o644 })]);
            const host = yield* sshd.hostFor('cert-login', { identity: { _tag: 'Key', file: keyPath, certificate: certPath } });
            const whoami = yield* ssh.run(host, ['id', '-un']);
            assert.strictEqual(whoami.trim(), 'root');
        }),
    );

    methods.effect(
        'scans host keys from the running sshd container',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const scanned = yield* SshKey.scan(sshd.served.dial.host, { port: sshd.served.dial.port, types: ['ed25519'], timeout: Duration.seconds(5) });
            assert.isTrue(scanned.includes(sshd.trusted));
        }),
    );
});
