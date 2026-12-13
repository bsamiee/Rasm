import { Buffer } from 'node:buffer';
import { hash } from 'node:crypto';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { run } from '@rasm/process/child/run';
import { SshKey } from '@rasm/ssh/key';
import { DateTime, Duration, Effect, FileSystem, Option, Path, Redacted, Result, Schema } from 'effect';
import { Digest } from 'effect/crypto';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true, concurrent: true })('keys', (methods) => {
    methods.effect(
        'validates OpenSSH public keys including security keys and comments while rejecting malformed lines',
        Effect.fnUntraced(function* () {
            const [ed25519, ecdsa, rsa] = yield* Effect.all([SshKey.generate('ed25519'), SshKey.generate('ecdsa-p256'), SshKey.generate({ name: 'rsa', modulusLength: 2048 })], { concurrency: 'unbounded' });
            const decode = Schema.decodeResult(SshKey.PublicKey);
            [ed25519.publicKey, `${ed25519.publicKey} alice@host`, ecdsa.publicKey, rsa.publicKey, 'sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIO3t68o5H+1oR9p4H8dX7Y7b3F3A8s0y2S0t4m8Y8P8pAAAABHNzaDo= hardware@key'].forEach((valid) => {
                assert.isTrue(Result.isSuccess(decode(valid)));
            });
            ['', 'not-a-key', `${ed25519.publicKey}\nextra`, `${ed25519.publicKey} bad\tcomment`, 'ssh-ed25519 AAAA', 'ssh-ed25519 !!invalid!!'].forEach((invalid) => {
                assert.isTrue(Result.isFailure(decode(invalid)));
            });
            assert.isTrue(Redacted.isRedacted(ed25519.privateKey));
            assert.isTrue(Redacted.value(ed25519.privateKey).includes('BEGIN OPENSSH PRIVATE KEY'));
        }),
    );

    methods.effect(
        'matches ssh-keygen -lf SHA-256 fingerprints for raw public keys and OpenSSH certificates',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const [dir, ca, subject] = yield* Effect.all([fs.makeTempDirectoryScoped(), SshKey.generate('ed25519'), SshKey.generate('ed25519')], { concurrency: 'unbounded' });
            const issuedAt = yield* DateTime.now;
            const cert = yield* SshKey.issueCertificate({
                publicKey: subject.publicKey,
                caPrivateKey: ca.privateKey,
                keyId: 'fp-cert',
                principals: ['root'],
                type: 'user',
                validAfter: issuedAt,
                validFor: Duration.hours(1),
            });
            const pubFile = path.join(dir, 'subject.pub');
            const certFile = path.join(dir, 'subject-cert.pub');
            yield* Effect.all([fs.writeFileString(pubFile, `${subject.publicKey}\n`), fs.writeFileString(certFile, `${cert}\n`)]);
            const [keyOutput, certOutput] = yield* Effect.all([run(['ssh-keygen', '-lf', pubFile, '-E', 'sha256']), run(['ssh-keygen', '-lf', certFile, '-E', 'sha256'])], { concurrency: 'unbounded' });
            const [, expectedKey] = keyOutput.stdout.trim().split(/\s+/u);
            const [, expectedCert] = certOutput.stdout.trim().split(/\s+/u);
            const [, keyBody] = subject.publicKey.split(' ');
            assertTrue(typeof keyBody === 'string');
            const expectedSha512 = `SHA512:${hash('sha512', Buffer.from(keyBody, 'base64'), 'buffer').toBase64({ omitPadding: true })}`;
            const fingerprints = Effect.all([SshKey.fingerprint(subject.publicKey, 'sha256'), SshKey.fingerprint(cert, 'sha256'), SshKey.fingerprint(subject.publicKey, 'sha512')]);
            assert.deepStrictEqual(yield* fingerprints, [expectedKey, expectedCert, expectedSha512]);
            assert.deepStrictEqual(yield* fingerprints.pipe(Effect.provide(Digest.layerWebCrypto)), [expectedKey, expectedCert, expectedSha512]);
        }),
    );

    methods.effect(
        'issues, parses, and verifies a user certificate with a validity interval and critical options',
        Effect.fnUntraced(function* () {
            const [ca, otherCa, subject] = yield* Effect.all([SshKey.generate('ed25519'), SshKey.generate('ed25519'), SshKey.generate('ed25519')], { concurrency: 'unbounded' });
            const issuedAt = DateTime.makeUnsafe('2026-01-02T03:04:05Z');
            const userCert = yield* SshKey.issueCertificate({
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
            const parsedUser = yield* SshKey.parseCertificate(userCert);
            assert.strictEqual(parsedUser.type, 'user');
            assert.strictEqual(parsedUser.keyId, 'deploy-key');
            assert.strictEqual(parsedUser.serial, 42n);
            assert.deepStrictEqual(parsedUser.principals, ['root', 'deploy']);
            assert.deepStrictEqual(parsedUser.criticalOptions, { 'force-command': '/usr/bin/true' });
            assert.deepStrictEqual(parsedUser.extensions, { 'permit-pty': '' });
            assert.deepStrictEqual(parsedUser.validAfter, Option.some(issuedAt));
            assert.deepStrictEqual(parsedUser.validBefore, Option.some(DateTime.makeUnsafe('2026-01-02T04:04:05Z')));
            assert.strictEqual(parsedUser.signatureKey, ca.publicKey);
            const midpoint = DateTime.addDuration(issuedAt, Duration.minutes(30));
            const expired = DateTime.addDuration(issuedAt, Duration.hours(2));
            const tooEarly = DateTime.subtractDuration(issuedAt, Duration.minutes(5));
            assert.isTrue(yield* SshKey.verifyCertificate(userCert, { caPublicKey: ca.publicKey, principal: 'root', type: 'user', knownCriticalOptions: ['force-command'], at: midpoint }));
            assert.isFalse(yield* SshKey.verifyCertificate(userCert, { caPublicKey: ca.publicKey, principal: 'root', type: 'user', at: midpoint }));
            assert.isFalse(yield* SshKey.verifyCertificate(userCert, { caPublicKey: otherCa.publicKey, principal: 'root', type: 'user', knownCriticalOptions: ['force-command'], at: midpoint }));
            assert.isFalse(yield* SshKey.verifyCertificate(userCert, { caPublicKey: ca.publicKey, principal: 'other', type: 'user', knownCriticalOptions: ['force-command'], at: midpoint }));
            assert.isFalse(yield* SshKey.verifyCertificate(userCert, { caPublicKey: ca.publicKey, principal: 'root', type: 'host', knownCriticalOptions: ['force-command'], at: midpoint }));
            assert.isFalse(yield* SshKey.verifyCertificate(userCert, { caPublicKey: ca.publicKey, principal: 'root', type: 'user', knownCriticalOptions: ['force-command'], at: expired }));
            assert.isFalse(yield* SshKey.verifyCertificate(userCert, { caPublicKey: ca.publicKey, principal: 'root', type: 'user', knownCriticalOptions: ['force-command'], at: tooEarly }));
            const [certType, certBody] = userCert.split(' ');
            assertTrue(typeof certType === 'string' && typeof certBody === 'string');
            const tamperedChar = certBody.at(-4) === 'A' ? 'B' : 'A';
            const tamperedCert = `${certType} ${certBody.slice(0, -4)}${tamperedChar}${certBody.slice(-3)}`;
            assert.isFalse(yield* SshKey.verifyCertificate(tamperedCert, { caPublicKey: ca.publicKey, principal: 'root', type: 'user', knownCriticalOptions: ['force-command'], at: midpoint }));
        }),
    );

    methods.effect(
        'issues a host certificate with explicit validity bounds and its host principals',
        Effect.fnUntraced(function* () {
            const [ca, subject] = yield* Effect.all([SshKey.generate('ed25519'), SshKey.generate('ed25519')], { concurrency: 'unbounded' });
            const issuedAt = DateTime.makeUnsafe('2026-01-02T03:04:05Z');
            const midpoint = DateTime.makeUnsafe('2026-01-02T03:34:05Z');
            const validBefore = DateTime.makeUnsafe('2026-01-02T04:04:05Z');
            const hostCert = yield* SshKey.issueCertificate({
                publicKey: subject.publicKey,
                caPrivateKey: ca.privateKey,
                keyId: 'edge-host',
                principals: ['web.example.internal', 'api.example.internal'],
                type: 'host',
                validAfter: issuedAt,
                validBefore,
            });
            const parsedHost = yield* SshKey.parseCertificate(hostCert);
            assert.strictEqual(parsedHost.type, 'host');
            assert.deepStrictEqual(parsedHost.principals, ['web.example.internal', 'api.example.internal']);
            assert.deepStrictEqual(parsedHost.validAfter, Option.some(issuedAt));
            assert.deepStrictEqual(parsedHost.validBefore, Option.some(validBefore));
            assert.isTrue(yield* SshKey.verifyCertificate(hostCert, { caPublicKey: ca.publicKey, principal: 'web.example.internal', type: 'host', at: midpoint }));
            assert.isFalse(yield* SshKey.verifyCertificate(hostCert, { caPublicKey: ca.publicKey, principal: 'web.example.internal', type: 'user', at: midpoint }));
            assert.isFalse(yield* SshKey.verifyCertificate(hostCert, { caPublicKey: ca.publicKey, principal: 'web.other.internal', type: 'host', at: midpoint }));
        }),
    );

    methods.effect(
        'refuses issuance with both an absolute end and relative validity interval',
        Effect.fnUntraced(function* () {
            const [ca, subject] = yield* Effect.all([SshKey.generate('ed25519'), SshKey.generate('ed25519')], { concurrency: 'unbounded' });
            const issuedAt = DateTime.makeUnsafe('2026-01-02T03:04:05Z');
            const conflictingBounds = yield* Effect.flip(
                SshKey.issueCertificate({
                    publicKey: subject.publicKey,
                    caPrivateKey: ca.privateKey,
                    keyId: 'conflict',
                    principals: ['root'],
                    validAfter: issuedAt,
                    validBefore: DateTime.addDuration(issuedAt, Duration.hours(1)),
                    validFor: Duration.hours(1),
                }),
            );
            assert.strictEqual(conflictingBounds.reason._tag, 'Protocol');
        }),
    );
});
