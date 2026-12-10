import { make } from '@effect/platform-node/NodeSocketServer';
import { assert, it } from '@effect/vitest';
import { SshError } from '@rasm/ssh/errors';
import { SshKey } from '@rasm/ssh/key';
import { Array, DateTime, Duration, Effect, Exit, FileSystem, Path, Redacted, Schema, Scope, Struct } from 'effect';
import { NetAddress } from 'effect/net';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { Sshd } from '#/sshd';

// --- [CONSTANTS] -----------------------------------------------------------------------

const listener = Array.make('sh', '-c', 'set -- $SSH_CONNECTION; echo "$4"');

// --- [OPERATIONS] ----------------------------------------------------------------------

const silent = make({ host: '127.0.0.1', port: 0 }).pipe(
    Effect.map(Struct.get('address')),
    Effect.filterOrFail(NetAddress.isInetAddress),
    Effect.map(({ port }) => ({ host: '127.0.0.1', port })),
);
const forkScope = Effect.flatMap(Effect.scope, Scope.fork);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(Sshd.layer, { excludeTestServices: true, concurrent: true })('login', (methods) => {
    methods.effect.each([
        { preferred: ['answering'], env: {}, taken: 'preferred' },
        { preferred: ['answering'], env: { SENT: 'sent' }, taken: 'preferred' },
        { preferred: ['refusing'], env: {}, taken: 'stated' },
        { preferred: ['refusing'], env: { SENT: 'sent' }, taken: 'stated' },
        { preferred: ['silent'], env: {}, taken: 'stated' },
        { preferred: ['refusing', 'silent', 'answering'], env: {}, taken: 'preferred' },
    ] as const)(
        'connects a host preferring $preferred dials, on a call sending $env, through its $taken dial',
        Effect.fnUntraced(function* ({ preferred, env, taken }) {
            const sshd = yield* Sshd;
            const [{ ssh }, answering, refusing, quiet] = yield* Effect.all([sshd.client, sshd.port, sshd.port, silent]);
            yield* sshd.startSshd(answering.inside);
            const dials = { answering: answering.dial, refusing: refusing.dial, silent: quiet };
            const host = yield* sshd.hostFor('dialed', { route: { _tag: 'Direct', preferred: Array.map(preferred, (kind) => ({ ...dials[kind], timeout: 1000 })) } });
            assert.strictEqual(yield* ssh.run(host, listener, { env }), `${{ preferred: answering.inside, stated: sshd.served.inside }[taken]}\n`);
        }),
    );

    methods.effect(
        'tries a preferred dial stating no port on the port of its host',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, { inside, dial }] = yield* Effect.all([sshd.client, sshd.port]);
            yield* sshd.startSshd(inside);
            const host = yield* sshd.hostFor('portless', {
                ...dial,
                route: {
                    _tag: 'Direct',
                    preferred: [
                        { host: dial.host, timeout: 1000 },
                        { ...sshd.served.dial, timeout: 1000 },
                    ],
                },
            });
            assert.strictEqual(yield* ssh.run(host, listener), `${inside}\n`);
        }),
    );

    methods.effect(
        'keeps a shared connection on its dial while it lives, and chooses the dial again for each connection that starts',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, { inside, dial }, answering] = yield* Effect.all([sshd.client, sshd.port, forkScope]);
            const host = yield* sshd.hostFor('chosen', { route: { _tag: 'Direct', preferred: [{ ...dial, timeout: 1000 }] } });
            yield* Scope.provide(sshd.startSshd(inside), answering);
            const first = yield* ssh.run(host, listener);
            yield* Scope.close(answering, Exit.void);
            const kept = yield* ssh.run(host, listener);
            const fallback = yield* Effect.andThen(ssh.terminate(host), ssh.run(host, listener));
            yield* sshd.startSshd(inside);
            const steady = yield* ssh.run(host, listener);
            const again = yield* Effect.andThen(ssh.terminate(host), ssh.run(host, listener));
            assert.deepStrictEqual([first, kept, fallback, steady, again], [`${inside}\n`, `${inside}\n`, `${sshd.served.inside}\n`, `${sshd.served.inside}\n`, `${inside}\n`]);
        }),
    );

    methods.effect(
        'replaces a shared connection when its destination changes under the same alias',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, { inside, dial }, original] = yield* Effect.all([sshd.client, sshd.port, sshd.hostFor('changed')]);
            yield* sshd.startSshd(inside);
            const changed = yield* sshd.hostFor('changed', dial);
            const first = yield* ssh.run(original, listener);
            const second = yield* ssh.run(changed, listener);
            assert.deepStrictEqual([first, second], [`${sshd.served.inside}\n`, `${inside}\n`]);
        }),
    );

    methods.effect(
        'reaches a host no dial of this machine reaches through its hop, on shared and own connections',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, { inside }] = yield* Effect.all([sshd.client, sshd.port]);
            yield* sshd.startSshd(inside);
            const hop = { name: 'hop', user: 'root', ...sshd.served.dial, identity: { _tag: 'Key', file: sshd.files.client }, trust: { _tag: 'HostKeys', keys: [sshd.trusted] } };
            const host = yield* sshd.hostFor('jumped', { host: sshd.name, port: inside, route: { _tag: 'Jump', hops: [hop] } });
            const shared = yield* ssh.run(host, listener);
            const own = yield* ssh.spawn(host, listener, { env: { SENT: 'sent' }, stdin: 'ignore' });
            assert.deepStrictEqual([shared, yield* Sshd.readLine(own, 'the own connection')], [`${inside}\n`, `${inside}`]);
        }),
    );

    methods.effect(
        'logs in with a key an agent holds',
        Effect.fnUntraced(function* () {
            const [sshd, fs, path, spawner] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path, ChildProcessSpawner.ChildProcessSpawner]);
            const [{ ssh }, folder] = yield* Effect.all([sshd.client, fs.makeTempDirectoryScoped()]);
            const socket = path.join(folder, 'agent');
            yield* Sshd.readLine(yield* ChildProcess.make('ssh-agent', ['-D', '-a', socket], { stdin: 'ignore' }), 'ssh-agent');
            const added = yield* spawner.exitCode(ChildProcess.make('ssh-add', ['-q', sshd.files.client], { env: { SSH_AUTH_SOCK: socket }, extendEnv: true, stdin: 'ignore' }));
            const host = yield* sshd.hostFor('agent', { identity: { _tag: 'Agent', socket } });
            assert.deepStrictEqual([added, yield* ssh.run(host, listener)], [0, `${sshd.served.inside}\n`]);
        }),
    );

    methods.effect(
        'logs in with a certificate to a host its authority signed, and with only that key reaches no login',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, certified, bare] = yield* Effect.all([
                sshd.client,
                sshd.hostFor(sshd.principal, { identity: { _tag: 'Key', file: sshd.files.certified, certificate: sshd.files.certificate }, trust: { _tag: 'Authority', keys: [sshd.signer] } }),
                sshd.hostFor('bare', { identity: { _tag: 'Key', file: sshd.files.certified } }),
            ]);
            assert.deepStrictEqual([yield* ssh.run(certified, listener), yield* Sshd.classify(ssh.run(bare, listener))], [`${sshd.served.inside}\n`, 'Unreachable']);
        }),
    );

    methods.effect.each(['HostKeys', 'Authority'] as const)(
        'refuses a host whose key its %s trust does not hold, and reports the failed verification',
        Effect.fnUntraced(function* (_tag) {
            const sshd = yield* Sshd;
            const [{ ssh }, host] = yield* Effect.all([sshd.client, sshd.hostFor(sshd.principal, { trust: { _tag, keys: ['ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl'] } })]);
            const failed = yield* Effect.flip(ssh.run(host, listener));
            assert.deepStrictEqual([yield* failed.pipe(Effect.fail, Sshd.classify), Schema.is(SshError)(failed) && failed.message.includes('Host key verification failed.')], ['Unreachable', true]);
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
