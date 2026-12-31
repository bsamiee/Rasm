import process from 'node:process';
import { makeNet } from '@effect/platform-node/NodeSocket';
import { make } from '@effect/platform-node/NodeSocketServer';
import { assert } from '@effect/vitest';
import { SshCertificate } from '@rasm/ssh/certificate';
import { SshClient } from '@rasm/ssh/client';
import { SshKey } from '@rasm/ssh/key';
import { Array, DateTime, Duration, Effect, Exit, Fiber, FileSystem, Option, Path, Predicate, Redacted, Ref, Schedule, Schema, Scope, Stream, Struct } from 'effect';
import { NetAddress } from 'effect/net';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { Socket } from 'effect/socket';
import { SecondClientRequest } from '#/second-client';
import { Sshd } from '#/sshd';

// --- [FIXTURES] ------------------------------------------------------------------------

const callers = Array.range(1, 8);
const connectionOf = Array.make('sh', '-c', 'echo "$SSH_CONNECTION"');
const handshake = Duration.toMillis(Duration.seconds(5));
const listener = Array.make('sh', '-c', 'set -- $SSH_CONNECTION; echo "$4"');

const firstLine = (handle: ChildProcessSpawner.ChildProcessHandle) => handle.stdout.pipe(Stream.decodeText, Stream.splitLines, Stream.runHead, Effect.flatMap(Effect.fromOption));

const silent = make({ host: '127.0.0.1', port: 0 }).pipe(
    Effect.map(Struct.get('address')),
    Effect.filterOrFail(NetAddress.isInetAddress),
    Effect.map(({ port }) => ({ host: '127.0.0.1', port })),
);

// --- [TESTS] ---------------------------------------------------------------------------

Sshd.describe('SshClient', (it) => {
    // --- [ROUTING]

    it.effect.each(['session', 'sftp', 'forward', 'dial'] as const)(
        'reports a %s on a host whose dial answers no login as unreachable',
        Effect.fnUntraced(function* (operation) {
            const sshd = yield* Sshd;
            const { dial } = yield* sshd.port;
            const { connection, folder } = yield* sshd.client('silent', dial);
            const bind = NetAddress.unixPathAddress(`${folder}/bound`);
            const connect = NetAddress.unixPathAddress('/run/none');
            const failed = yield* { session: Effect.flip(connection.session()), sftp: Effect.flip(connection.sftp), forward: Effect.flip(connection.forward({ _tag: 'Local', bind, connect })), dial: Effect.flip(connection.dial(connect)) }[operation];
            assert.strictEqual(failed._tag === 'SshError' && failed.reason._tag, 'Unreachable');
        }),
    );

    it.effect(
        'reports a refused dial as unreachable with the client output trimmed',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const port = yield* sshd.vacantPort;
            const { connection } = yield* sshd.client('refused', { host: '127.0.0.1', port });
            assert.deepStrictEqual((yield* Effect.flip(connection.start)).reason, { _tag: 'Unreachable', output: `ssh: connect to host 127.0.0.1 port ${port}: Connection refused` });
        }),
    );

    it.effect(
        'reaches a host that was unreachable once its dial answers a login',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const { containerPort, dial } = yield* sshd.port;
            const { connection, run } = yield* sshd.client('woken', dial);
            const before = yield* Effect.flip(connection.start);
            yield* sshd.startSshd(containerPort);
            assert.deepStrictEqual([before.reason._tag, yield* run(listener)], ['Unreachable', `${containerPort}\n`]);
        }),
    );

    it.effect(
        'ends at the timeout of a command the dial of a host that takes the connection and answers nothing, as never started',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const { connection } = yield* sshd.client('mute', yield* silent);
            const failure = yield* Effect.flip(connection.run(['true'], { timeout: '1 second' }));
            assert.strictEqual(failure._tag === 'ProcessError' && failure.reason._tag, 'StartTimedOut');
        }),
    );

    it.effect.each([
        { preferred: ['answering'], dialed: 'preferred' },
        { preferred: ['refusing'], dialed: 'stated' },
        { preferred: ['silent'], dialed: 'stated' },
        { preferred: ['refusing', 'silent', 'answering'], dialed: 'preferred' },
    ] as const)(
        'connects a host preferring $preferred dials through its $dialed dial',
        Effect.fnUntraced(function* ({ preferred, dialed }) {
            const sshd = yield* Sshd;
            const [answering, refusing, quiet] = yield* Effect.all([sshd.port, sshd.port, silent]);
            yield* sshd.startSshd(answering.containerPort);
            const dials = { answering: answering.dial, refusing: refusing.dial, silent: quiet };
            const { run } = yield* sshd.client('dialed', { route: { _tag: 'Direct', preferred: Array.map(preferred, (kind) => ({ ...dials[kind], timeout: kind === 'silent' ? 1000 : handshake })) } });
            assert.strictEqual(yield* run(listener), `${{ preferred: answering.containerPort, stated: sshd.sshEndpoint.containerPort }[dialed]}\n`);
        }),
    );

    it.effect(
        'tries a preferred dial stating no port on the port of its host',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const { containerPort, dial } = yield* sshd.port;
            yield* sshd.startSshd(containerPort);
            const preferred = [
                { host: dial.host, timeout: handshake },
                { ...sshd.sshEndpoint.dial, timeout: handshake },
            ];
            const { run } = yield* sshd.client('portless', { ...dial, route: { _tag: 'Direct', preferred } });
            assert.strictEqual(yield* run(listener), `${containerPort}\n`);
        }),
    );

    it.effect(
        'keeps a shared connection on its dial while it lives, and chooses the dial again for each connection that starts',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ containerPort, dial }, answering] = yield* Effect.all([sshd.port, Effect.flatMap(Effect.scope, Scope.fork)]);
            const { connection, run } = yield* sshd.client('chosen', { route: { _tag: 'Direct', preferred: [{ ...dial, timeout: handshake }] } });
            yield* Scope.provide(sshd.startSshd(containerPort), answering);
            const first = yield* run(listener);
            yield* Scope.close(answering, Exit.void);
            const reusedListener = yield* run(listener);
            const fallback = yield* Effect.andThen(connection.terminate, run(listener));
            yield* sshd.startSshd(containerPort);
            const steady = yield* run(listener);
            const again = yield* Effect.andThen(connection.terminate, run(listener));
            assert.deepStrictEqual([first, reusedListener, fallback, steady, again], [`${containerPort}\n`, `${containerPort}\n`, `${sshd.sshEndpoint.containerPort}\n`, `${sshd.sshEndpoint.containerPort}\n`, `${containerPort}\n`]);
        }),
    );

    it.effect(
        'reaches the new address of a destination that changes under the same name',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh, run }, { containerPort, dial }] = yield* Effect.all([sshd.client('changed'), sshd.port]);
            yield* sshd.startSshd(containerPort);
            const first = yield* run(listener);
            const changedConnection = yield* ssh.connect(sshd.destination('changed', dial));
            assert.deepStrictEqual([first, yield* sshd.runForStdout(changedConnection)(listener)], [`${sshd.sshEndpoint.containerPort}\n`, `${containerPort}\n`]);
        }),
    );

    it.effect(
        'reaches a host no dial of this machine reaches through its hop, on the shared connection and on one carrying variables of its own',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const { containerPort } = yield* sshd.port;
            yield* sshd.startSshd(containerPort);
            const hop = { name: 'hop', user: 'root', ...sshd.sshEndpoint.dial, identity: { _tag: 'File', paths: [sshd.files.client] }, trust: { _tag: 'HostKeys', keys: [sshd.hostKey] } } as const;
            const { connection, run } = yield* sshd.client('jumped', { host: sshd.name, port: containerPort, route: { _tag: 'Jump', hops: [hop] } });
            const script = 'set -- $SSH_CONNECTION; echo "$4 $SENT"';
            const own = yield* Effect.all([connection.command(ChildProcess.make(script, { shell: true }), { env: { SENT: 'sent' }, stdin: 'ignore' }), connection.command(ChildProcess.make(script, { shell: true, env: { SENT: Redacted.make('hidden') } }), { stdin: 'ignore' })]);
            const printed = yield* Effect.forEach(own, (command) => Effect.flatMap(command, firstLine));
            assert.deepStrictEqual([yield* run(listener), ...printed, own.some(({ args }) => args.some((word) => !Predicate.isString(word) || word.includes('hidden')))], [`${containerPort}\n`, `${containerPort} sent`, `${containerPort} hidden`, false]);
        }),
    );

    it.effect(
        'runs a command through the proxy command of its route',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const { run } = yield* sshd.client('proxied', { route: { _tag: 'ProxyCommand', command: ['nc', sshd.sshEndpoint.dial.host, `${sshd.sshEndpoint.dial.port}`] } });
            assert.strictEqual(yield* run(listener), `${sshd.sshEndpoint.containerPort}\n`);
        }),
    );

    // --- [CONFIGURATION]

    it.effect(
        'reaches an alias through the jump host of a configuration that includes another file, as the OpenSSH client resolves both',
        Effect.fnUntraced(function* () {
            const [sshd, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const { containerPort } = yield* sshd.port;
            yield* sshd.startSshd(containerPort);
            const folder = yield* fs.makeTempDirectoryScoped();
            const { host, port } = sshd.sshEndpoint.dial;
            const files = { config: path.join(folder, 'config'), hosts: path.join(folder, 'hosts'), known: path.join(folder, 'known_hosts') };
            const shared = `  IdentityFile ${sshd.files.client}\n  UserKnownHostsFile ${files.known}\n`;
            yield* fs.writeFileString(files.config, `Include ${files.hosts}\nHost *\n  User root\n  RemoteCommand hostname\n`, { mode: 0o600 });
            yield* fs.writeFileString(files.hosts, `Host bastion\n  HostName ${host}\n  Port ${port}\n${shared}Host prod\n  HostName ${sshd.name}\n  Port ${containerPort}\n  ProxyJump bastion\n${shared}`, { mode: 0o600 });
            yield* fs.writeFileString(files.known, `[${host}]:${port} ${sshd.hostKey}\n[${sshd.name}]:${containerPort} ${sshd.hostKey}\n`);
            const { ssh } = yield* sshd.client('unused');
            const connection = yield* ssh.connect({ name: 'prod', config: [files.config], persist: 30_000 });
            yield* Effect.addFinalizer(() => Effect.ignore(connection.terminate));
            const resolved = yield* connection.configuration;
            assert.deepStrictEqual([yield* sshd.runForStdout(connection)(listener), Struct.pick(resolved, ['hostname', 'user', 'proxyjump'])], [`${containerPort}\n`, { hostname: [sshd.name], user: ['root'], proxyjump: ['bastion'] }]);
        }),
    );

    it.effect(
        'shares the connection of an alias whose file persists none, logged in by the included host, the holding Match conditions, and the second key its wildcard block adds under a %h path',
        Effect.fnUntraced(function* () {
            const [sshd, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const { host, port } = sshd.sshEndpoint.dial;
            const folder = yield* fs.makeTempDirectoryScoped();
            const files = { config: path.join(folder, 'config'), hosts: path.join(folder, 'hosts'), known: path.join(folder, 'known_hosts') };
            yield* fs.makeDirectory(path.join(folder, host));
            yield* fs.copyFile(sshd.files.client, path.join(folder, host, 'accepted'));
            yield* fs.writeFileString(files.config, `Include ${files.hosts}\nMatch exec "false"\n  User nobody\nMatch host ${host} exec "test %p = ${port}"\n  User root\nHost *.example\n  IdentityFile ${folder}/%h/accepted\n  ControlPersist no\n`, { mode: 0o600 });
            yield* fs.writeFileString(files.hosts, `Host web web.example\n  HostName ${host}\n  Port ${port}\n  UserKnownHostsFile ${files.known}\n  IdentityFile ${sshd.files.authority}\n`, { mode: 0o600 });
            yield* fs.writeFileString(files.known, `[${host}]:${port} ${sshd.hostKey}\n`);
            const { ssh } = yield* sshd.client('unused');
            const opened = (name: string) => Effect.acquireRelease(ssh.connect({ name, config: [files.config] }), ({ terminate }) => Effect.ignore(terminate));
            const [connection, outside] = yield* Effect.all([opened('web.example'), opened('web')]);
            const { hostname, user, identityfile } = yield* connection.configuration;
            const whoami = yield* sshd.runForStdout(connection)(['whoami']);
            const error = yield* Effect.flip(outside.start);
            assert.deepStrictEqual({ hostname, user, identityfile, whoami }, { hostname: [host], user: ['root'], identityfile: [sshd.files.authority, `${folder}/%h/accepted`], whoami: 'root\n' });
            assert.match(error.message, /Permission denied/v);
        }),
    );

    // --- [IDENTITY]

    it.effect(
        'logs in with a key an agent holds',
        Effect.fnUntraced(function* () {
            const [sshd, fs, path, spawner] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path, ChildProcessSpawner.ChildProcessSpawner]);
            const socket = path.join(yield* fs.makeTempDirectoryScoped(), 'agent');
            yield* Effect.flatMap(ChildProcess.make('ssh-agent', ['-D', '-a', socket], { stdin: 'ignore' }), firstLine);
            yield* spawner.exitCode(ChildProcess.make('ssh-add', ['-q', sshd.files.client], { env: { SSH_AUTH_SOCK: socket }, extendEnv: true, stdin: 'ignore' }));
            const { run } = yield* sshd.client('agent', { identity: { _tag: 'Agent', socket } });
            assert.strictEqual(yield* run(listener), `${sshd.sshEndpoint.containerPort}\n`);
        }),
    );

    it.effect(
        'logs in with a certificate to a host its authority signed, and with only that key reaches no login',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const file = sshd.files.certified;
            const [{ run }, bare] = yield* Effect.all([sshd.client(sshd.principal, { identity: { _tag: 'File', paths: [file], certificate: sshd.files['certificate.pub'] }, trust: { _tag: 'CertAuthority', keys: [sshd.signer] } }), sshd.client('bare', { identity: { _tag: 'File', paths: [file] } })]);
            assert.deepStrictEqual([yield* run(listener), (yield* Effect.flip(bare.connection.start)).reason._tag], [`${sshd.sshEndpoint.containerPort}\n`, 'Unreachable']);
        }),
    );

    it.effect(
        'logs in with a generated key and the certificate issued for it under the authority the server trusts',
        Effect.fnUntraced(function* () {
            const [sshd, fs] = yield* Effect.all([Sshd, FileSystem.FileSystem]);
            const [subject, authority, now] = yield* Effect.all([SshKey.generate('ed25519'), fs.readFileString(sshd.files.authority), DateTime.now]);
            const certificate = yield* SshCertificate.issue(subject.publicKey, { authority: Redacted.make(authority), keyId: 'issued', principals: ['root'], validAfter: DateTime.subtractDuration(now, Duration.minutes(5)), validBefore: Duration.hours(1), criticalOptions: { 'force-command': 'id -un' } });
            const { run } = yield* sshd.client('issued', { identity: { _tag: 'PrivateKey', key: subject.privateKey, certificate } });
            assert.strictEqual(yield* run(['true']), 'root\n');
        }),
    );

    // --- [TRUST]

    it.effect.each(['HostKeys', 'CertAuthority'] as const)(
        'refuses a host whose key its %s trust does not hold, and reports the failed verification',
        Effect.fnUntraced(function* (_tag) {
            const sshd = yield* Sshd;
            const { connection } = yield* sshd.client(sshd.principal, { trust: { _tag, keys: ['ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl'] } });
            const failed = yield* Effect.flip(connection.start);
            assert.deepStrictEqual([failed.reason._tag, failed.message.includes('Host key verification failed.')], ['Unreachable', true]);
        }),
    );

    it.effect(
        'trusts a host by a known hosts file it is given',
        Effect.fnUntraced(function* () {
            const [sshd, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const known = path.join(yield* fs.makeTempDirectoryScoped(), 'known_hosts');
            yield* fs.writeFileString(known, `[${sshd.sshEndpoint.dial.host}]:${sshd.sshEndpoint.dial.port} ${sshd.hostKey}\n`);
            const { run } = yield* sshd.client('known', { trust: { _tag: 'KnownHosts', files: [known] } });
            assert.strictEqual(yield* run(listener), `${sshd.sshEndpoint.containerPort}\n`);
        }),
    );

    it.effect(
        'keeps the host key it learned on first use across a changed configuration and a new connection',
        Effect.fnUntraced(function* () {
            const [sshd, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const { ssh, connection, folder } = yield* sshd.client('learned', { trust: { _tag: 'AcceptNew' } });
            const known = path.join(folder, 'learned', 'tofu_hosts');
            yield* connection.start;
            const learned = yield* fs.readFileString(known);
            const changed = yield* ssh.connect(sshd.destination('learned', { trust: { _tag: 'AcceptNew' }, keepalive: { interval: 5000, count: 3 } }));
            yield* Effect.addFinalizer(() => Effect.ignore(changed.terminate));
            yield* changed.start;
            assert.deepStrictEqual([learned.includes(sshd.hostKey), yield* fs.readFileString(known)], [true, learned]);
        }),
    );

    it.effect(
        'scans the host key a server offers, and trusts that server by it',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const keys = yield* SshKey.scan(sshd.sshEndpoint.dial.host, { port: sshd.sshEndpoint.dial.port, types: ['ed25519'], timeout: handshake });
            const { run } = yield* sshd.client('scanned', { trust: { _tag: 'HostKeys', keys } });
            assert.deepStrictEqual([keys.map(String), yield* run(listener)], [[sshd.hostKey], `${sshd.sshEndpoint.containerPort}\n`]);
        }),
    );

    it.effect(
        'answers the key a host gives for one type where it never answers for another',
        Effect.fnUntraced(function* () {
            const [sshd, hangs] = yield* Effect.all([Sshd, Ref.make(true)]);
            const server = yield* make({ host: '127.0.0.1', port: 0 });
            const { port } = yield* Effect.fromOption(Option.liftPredicate(server.address, NetAddress.isInetAddress));
            const carry = (from: Socket.Socket, to: Socket.Socket) => Effect.flatMap(to.writer, (writer) => Stream.runForEach(Socket.toStream(from), writer.write));
            const answer = (inbound: Socket.Socket) => Effect.flatMap(makeNet(sshd.sshEndpoint.dial), (host) => Effect.raceFirst(carry(inbound, host), carry(host, inbound)));
            yield* server.run((inbound) => Effect.flatMap(Ref.getAndSet(hangs, false), (first) => (first ? Effect.never : answer(inbound))).pipe(Effect.scoped, Effect.ignore)).pipe(Effect.forkScoped);
            const keys = yield* SshKey.scan('127.0.0.1', { port, types: ['rsa', 'ed25519'], timeout: handshake });
            assert.deepStrictEqual(keys.map(String), [sshd.hostKey]);
        }),
    );

    // --- [MULTIPLEXING]

    it.effect(
        'reports the process of a live shared connection, and none once it is terminated',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const { connection } = yield* sshd.client('terminated');
            const pid = yield* connection.start;
            const live = yield* connection.check;
            yield* connection.terminate;
            assert.deepStrictEqual([live, yield* connection.check], [Option.some(pid), Option.none()]);
        }),
    );

    it.effect.each([
        { label: 'answers', signal: 0 },
        { label: 'no longer answers', signal: 'SIGSTOP' },
    ] as const)(
        'ends with the scope of a client without a folder a shared connection whose control master $label',
        Effect.fnUntraced(function* ({ signal }) {
            const sshd = yield* Sshd;
            const pid = yield* SshClient.make().pipe(
                Effect.flatMap(({ connect }) => connect(sshd.destination('scoped'))),
                Effect.flatMap(({ start }) => start),
                Effect.tap((master) => Effect.sync(() => process.kill(master, signal))),
                Effect.scoped,
            );
            const failure = yield* Effect.try({ try: () => process.kill(pid, 0), catch: (cause) => ({ cause }) }).pipe(Effect.repeat(Schedule.spaced('20 millis')), Effect.flip, Effect.timeout('5 seconds'));
            assert.propertyVal(failure.cause, 'code', 'ESRCH');
        }),
    );

    it.effect(
        'runs the concurrent first calls of two clients on one folder, and every call after them, over one connection',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const { folder, run } = yield* sshd.client('shared');
            const second = yield* Effect.flatMap(SshClient.make(folder), ({ connect }) => connect(sshd.destination('shared')));
            const runs = [run, sshd.runForStdout(second)] as const;
            const first = yield* Effect.forEach(callers, (index) => runs[index % 2 === 0 ? 0 : 1](connectionOf), { concurrency: 'unbounded' });
            const later = yield* Effect.forEach(callers, (index) => runs[index % 2 === 0 ? 1 : 0](connectionOf), { concurrency: 'unbounded' });
            assert.deepStrictEqual(Array.dedupe([...first, ...later]), [Array.headNonEmpty(first)]);
        }),
    );

    it.effect(
        'runs the calls of a second process on the folder over the connection of the first',
        Effect.fnUntraced(function* () {
            const [sshd, path] = yield* Effect.all([Sshd, Path.Path]);
            const { folder, run } = yield* sshd.client('process');
            const mine = yield* run(connectionOf);
            const request = yield* Schema.encodeEffect(SecondClientRequest)({ folder, destination: sshd.destination('process'), forward: Option.none(), calls: 4, command: connectionOf });
            const peer = yield* ChildProcess.make(process.execPath, [path.join(import.meta.dirname, 'second-client.ts'), request], { stdin: 'ignore', stderr: 'inherit' });
            assert.deepStrictEqual(yield* Effect.flatMap(firstLine(peer), Schema.decodeEffect(SecondClientRequest.response)), [mine, mine, mine, mine]);
        }),
    );

    it.effect(
        'fails the command a killed shared connection carried, and runs the concurrent calls after it over one new connection',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const { connection, run } = yield* sshd.client('killed');
            const running = yield* Effect.flatten(connection.command(ChildProcess.make('echo "$SSH_CONNECTION"; exec cat', { shell: true })));
            const before = yield* firstLine(running);
            const pid = yield* Effect.flatMap(connection.check, Effect.fromOption);
            yield* Effect.sync(() => process.kill(pid, 'SIGKILL'));
            const code = yield* running.exitCode;
            const after = yield* Effect.forEach(callers, () => run(connectionOf), { concurrency: 'unbounded' });
            assert.deepStrictEqual([code, Array.dedupe(after).length, after.includes(`${before}\n`)], [255, 1, false]);
        }),
    );

    it.effect(
        'lets a running command finish after a stop request, and runs the next call over a new connection',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ connection, run }, folder] = yield* Effect.all([sshd.client('stopped'), sshd.scratch]);
            yield* run(['mkfifo', `${folder}/ready`, `${folder}/gate`]);
            const running = yield* Effect.forkScoped(run(['sh', '-c', `echo "$SSH_CONNECTION" > ${folder}/ready; cat ${folder}/gate; echo finished`]));
            const before = yield* run(['cat', `${folder}/ready`]);
            yield* connection.stop;
            const after = yield* run(['sh', '-c', `echo released > ${folder}/gate; echo "$SSH_CONNECTION"`]);
            assert.deepStrictEqual([yield* Fiber.join(running), after === before], ['released\nfinished\n', false]);
        }),
    );

    it.effect(
        'reports a command whose shared connection an exit request ended as disconnected, and runs the next call over a new connection',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ connection, run }, folder] = yield* Effect.all([sshd.client('exited'), sshd.scratch]);
            yield* run(['mkfifo', `${folder}/ready`, `${folder}/gate`]);
            const running = yield* run(['sh', '-c', `echo "$SSH_CONNECTION" > ${folder}/ready; cat ${folder}/gate`]).pipe(Effect.flip, Effect.forkScoped);
            const before = yield* run(['cat', `${folder}/ready`]);
            yield* connection.terminate;
            const error = yield* Fiber.join(running);
            const after = yield* run(['sh', '-c', `: <> ${folder}/gate; echo "$SSH_CONNECTION"`]);
            assert.deepStrictEqual([sshd.reasonOf(error), after === before], ['Disconnected', false]);
        }),
    );
});
