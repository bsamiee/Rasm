import process from 'node:process';
import { makeNet } from '@effect/platform-node/NodeSocket';
import { make } from '@effect/platform-node/NodeSocketServer';
import { assert } from '@effect/vitest';
import { ExitError } from '@rasm/process/errors';
import { SshClient } from '@rasm/ssh/client';
import { SshError } from '@rasm/ssh/errors';
import { Forward } from '@rasm/ssh/forward';
import { SshKey } from '@rasm/ssh/key';
import { Array, Bytes, DateTime, Deferred, Duration, Effect, Exit, Fiber, FileSystem, Option, Path, PlatformError, Redacted, Schema, Scope, Sink, Stream, Struct } from 'effect';
import { Host, NetAddress } from 'effect/net';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { Socket } from 'effect/socket';
import { PeerRequest } from '#/second-client';
import { Sshd } from '#/sshd';

// --- [CONSTANTS] -----------------------------------------------------------------------

const listener = Array.make('sh', '-c', 'set -- $SSH_CONNECTION; echo "$4"');
const connection = Array.make('sh', '-c', 'echo "$SSH_CONNECTION"');
const callers = Array.range(1, 8);
const banner = 'SSH-2.0-';

// --- [OPERATIONS] ----------------------------------------------------------------------

const firstLine = (handle: ChildProcessSpawner.ChildProcessHandle) => handle.stdout.pipe(Stream.decodeText, Stream.splitLines, Stream.runHead, Effect.flatMap(Effect.fromOption));
const greeting = (socket: Socket.Socket) => Socket.toStream(socket).pipe(Stream.decodeText, Stream.runHead, Effect.map(Option.map((text) => text.slice(0, banner.length))));
const silent = make({ host: '127.0.0.1', port: 0 }).pipe(
    Effect.map(Struct.get('address')),
    Effect.filterOrFail(NetAddress.isInetAddress),
    Effect.map(({ port }) => ({ host: '127.0.0.1', port })),
);

// --- [TESTS] ---------------------------------------------------------------------------

Sshd.describe('SshClient', (it) => {
    it.effect.each([
        { status: 7, env: {} },
        { status: 255, env: {} },
        { status: 255, env: { SENT: 'sent' } },
    ])(
        'fails a command exiting $status, sent with environment $env beside a live shared connection, with its exit status and output',
        Effect.fnUntraced(function* ({ status, env }) {
            const sshd = yield* Sshd;
            const [{ ssh }, host] = yield* Effect.all([sshd.client, sshd.destination('exits')]);
            yield* ssh.run(host, ['true']);
            const failed = yield* Effect.flip(ssh.run(host, ['sh', '-c', `echo printed; echo refused >&2; exit ${status}`], { env }));
            assert.deepStrictEqual(Option.liftPredicate(failed, Schema.is(ExitError)).pipe(Option.map(Struct.pick(['reason', 'stdout', 'stderr']))), Option.some({ reason: { _tag: 'Exited', code: status }, stdout: 'printed\n', stderr: 'refused\n' } as const));
        }),
    );

    it.effect(
        'carries the environment of a call to its command',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host] = yield* Effect.all([sshd.client, sshd.destination('printed')]);
            assert.strictEqual(yield* ssh.run(host, ['sh', '-c', 'printf "[%s][%s]" "$GREETING" "$SECOND"'], { env: { GREETING: 'two words "quoted"', SECOND: 'second' } }), '[two words "quoted"][second]');
        }),
    );

    it.effect.each(['run', 'sent', 'copy', 'forward'] as const)(
        'reports a %s on a host whose dial answers no login as unreachable',
        Effect.fnUntraced(function* (call) {
            const [sshd, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ ssh }, { dial }, folder] = yield* Effect.all([sshd.client, sshd.port, fs.makeTempDirectoryScoped()]);
            const [host, spec] = yield* Effect.all([sshd.destination('silent', dial), Forward.local(path.join(folder, 'bound'), '127.0.0.1:22')]);
            yield* fs.writeFileString(path.join(folder, 'data'), 'data');
            const failed = yield* {
                run: Effect.flip(ssh.run(host, ['true'])),
                sent: Effect.flip(ssh.run(host, ['true'], { env: { SENT: 'sent' } })),
                copy: ssh.sftp(host).pipe(
                    Effect.flatMap((session) => session.upload(path.join(folder, 'data'), '/tmp/data')),
                    Effect.scoped,
                    Effect.flip,
                ),
                forward: Effect.flip(ssh.forward(host, spec)),
            }[call];
            assert.strictEqual(Schema.is(SshError)(failed) && failed.reason._tag, 'Unreachable');
        }),
    );

    it.effect(
        'reports a refused dial as unreachable with the client output trimmed',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, port] = yield* Effect.all([sshd.client, sshd.unbound]);
            const failed = yield* Effect.flip(ssh.run(yield* sshd.destination('refused', { host: '127.0.0.1', port }), ['true']));
            assert.deepStrictEqual(Schema.is(SshError)(failed) && failed.reason, { _tag: 'Unreachable', output: `ssh: connect to host 127.0.0.1 port ${port}: Connection refused` });
        }),
    );

    it.effect(
        'reaches a host that was unreachable once its dial answers a login',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, { inside, dial }] = yield* Effect.all([sshd.client, sshd.port]);
            const host = yield* sshd.destination('woken', dial);
            const before = yield* Effect.flip(ssh.run(host, ['true']));
            yield* sshd.startSshd(inside);
            assert.deepStrictEqual([Schema.is(SshError)(before) && before.reason._tag, yield* ssh.run(host, listener)], ['Unreachable', `${inside}\n`]);
        }),
    );

    it.effect.each([
        { preferred: ['answering'], env: {}, taken: 'preferred' },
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
            const host = yield* sshd.destination('dialed', { route: { _tag: 'Direct', preferred: Array.map(preferred, (kind) => ({ ...dials[kind], timeout: 1000 })) } });
            assert.strictEqual(yield* ssh.run(host, listener, { env }), `${{ preferred: answering.inside, stated: sshd.served.inside }[taken]}\n`);
        }),
    );

    it.effect(
        'tries a preferred dial stating no port on the port of its host',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, { inside, dial }] = yield* Effect.all([sshd.client, sshd.port]);
            yield* sshd.startSshd(inside);
            const host = yield* sshd.destination('portless', {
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

    it.effect(
        'keeps a shared connection on its dial while it lives, and chooses the dial again for each connection that starts',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, { inside, dial }, answering] = yield* Effect.all([sshd.client, sshd.port, Effect.flatMap(Effect.scope, Scope.fork)]);
            const host = yield* sshd.destination('chosen', { route: { _tag: 'Direct', preferred: [{ ...dial, timeout: 1000 }] } });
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

    it.effect(
        'replaces a shared connection when its destination changes under the same alias',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, { inside, dial }, original] = yield* Effect.all([sshd.client, sshd.port, sshd.destination('changed')]);
            yield* sshd.startSshd(inside);
            const first = yield* ssh.run(original, listener);
            const second = yield* ssh.run(yield* sshd.destination('changed', dial), listener);
            assert.deepStrictEqual([first, second], [`${sshd.served.inside}\n`, `${inside}\n`]);
        }),
    );

    it.effect(
        'reaches a host no dial of this machine reaches through its hop, on shared and own connections',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, { inside }] = yield* Effect.all([sshd.client, sshd.port]);
            yield* sshd.startSshd(inside);
            const hop = { name: 'hop', user: 'root', ...sshd.served.dial, identity: { _tag: 'Key', file: sshd.files.client }, trust: { _tag: 'HostKeys', keys: [sshd.trusted] } };
            const host = yield* sshd.destination('jumped', { host: sshd.name, port: inside, route: { _tag: 'Jump', hops: [hop] } });
            const shared = yield* ssh.run(host, listener);
            const own = yield* Effect.flatMap(ssh.spawn(host, listener, { env: { SENT: 'sent' }, stdin: 'ignore' }), firstLine);
            assert.deepStrictEqual([shared, own], [`${inside}\n`, `${inside}`]);
        }),
    );

    it.effect(
        'logs in with a key an agent holds',
        Effect.fnUntraced(function* () {
            const [sshd, fs, path, spawner] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path, ChildProcessSpawner.ChildProcessSpawner]);
            const [{ ssh }, folder] = yield* Effect.all([sshd.client, fs.makeTempDirectoryScoped()]);
            const socket = path.join(folder, 'agent');
            yield* Effect.flatMap(ChildProcess.make('ssh-agent', ['-D', '-a', socket], { stdin: 'ignore' }), firstLine);
            yield* spawner.exitCode(ChildProcess.make('ssh-add', ['-q', sshd.files.client], { env: { SSH_AUTH_SOCK: socket }, extendEnv: true, stdin: 'ignore' }));
            assert.strictEqual(yield* ssh.run(yield* sshd.destination('agent', { identity: { _tag: 'Agent', socket } }), listener), `${sshd.served.inside}\n`);
        }),
    );

    it.effect(
        'logs in with a certificate to a host its authority signed, and with only that key reaches no login',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, certified, bare] = yield* Effect.all([
                sshd.client,
                sshd.destination(sshd.principal, { identity: { _tag: 'Key', file: sshd.files.certified, certificate: sshd.files.certificate }, trust: { _tag: 'Authority', keys: [sshd.signer] } }),
                sshd.destination('bare', { identity: { _tag: 'Key', file: sshd.files.certified } }),
            ]);
            const refused = yield* Effect.flip(ssh.run(bare, listener));
            assert.deepStrictEqual([yield* ssh.run(certified, listener), Schema.is(SshError)(refused) && refused.reason._tag], [`${sshd.served.inside}\n`, 'Unreachable']);
        }),
    );

    it.effect(
        'logs in with a user certificate SshKey issues under the authority the server trusts',
        Effect.fnUntraced(function* () {
            const [sshd, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ ssh }, folder, subject, authority, now] = yield* Effect.all([sshd.client, fs.makeTempDirectoryScoped(), SshKey.generate('ed25519'), fs.readFileString(sshd.files.authority), DateTime.now]);
            const certificate = yield* SshKey.issueCertificate({ publicKey: subject.publicKey, caPrivateKey: Redacted.make(authority), keyId: 'issued', principals: ['root'], type: 'user', validAfter: DateTime.subtractDuration(now, Duration.minutes(5)), validFor: Duration.hours(1) });
            const key = path.join(folder, 'issued');
            const certified = path.join(folder, 'issued-cert.pub');
            yield* Effect.all([fs.writeFileString(key, Redacted.value(subject.privateKey), { mode: 0o600 }), fs.writeFileString(certified, `${certificate}\n`)]);
            assert.strictEqual(yield* ssh.run(yield* sshd.destination('issued', { identity: { _tag: 'Key', file: key, certificate: certified } }), ['id', '-un']), 'root\n');
        }),
    );

    it.effect.each(['HostKeys', 'Authority'] as const)(
        'refuses a host whose key its %s trust does not hold, and reports the failed verification',
        Effect.fnUntraced(function* (_tag) {
            const sshd = yield* Sshd;
            const [{ ssh }, host] = yield* Effect.all([sshd.client, sshd.destination(sshd.principal, { trust: { _tag, keys: ['ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl'] } })]);
            const failed = yield* Effect.flip(ssh.run(host, listener));
            assert.deepStrictEqual([Schema.is(SshError)(failed) && failed.reason._tag, failed.message.includes('Host key verification failed.')], ['Unreachable', true]);
        }),
    );

    it.effect(
        'trusts a host by a known hosts file it is given',
        Effect.fnUntraced(function* () {
            const [sshd, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ ssh }, folder] = yield* Effect.all([sshd.client, fs.makeTempDirectoryScoped()]);
            const known = path.join(folder, 'known_hosts');
            yield* fs.writeFileString(known, `[${sshd.served.dial.host}]:${sshd.served.dial.port} ${sshd.trusted}\n`);
            assert.strictEqual(yield* ssh.run(yield* sshd.destination('known', { trust: { _tag: 'KnownHosts', files: [known] } }), listener), `${sshd.served.inside}\n`);
        }),
    );

    it.effect(
        'keeps the host key it learned on first use across a changed configuration and a new connection',
        Effect.fnUntraced(function* () {
            const [sshd, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ ssh, folder }, host, changed] = yield* Effect.all([sshd.client, sshd.destination('learned', { trust: { _tag: 'AcceptNew' } }), sshd.destination('learned', { trust: { _tag: 'AcceptNew' }, keepalive: { interval: 5000, count: 3 } })]);
            const known = path.join(folder, host.name, 'tofu_hosts');
            yield* ssh.run(host, ['true']);
            const learned = yield* fs.readFileString(known);
            yield* Effect.andThen(ssh.terminate(host), ssh.run(changed, ['true']));
            assert.deepStrictEqual([learned.includes(sshd.trusted), yield* fs.readFileString(known)], [true, learned]);
        }),
    );

    it.effect(
        'runs a command through the proxy command of its route',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host] = yield* Effect.all([sshd.client, sshd.destination('proxied', { route: { _tag: 'ProxyCommand', command: ['nc', sshd.served.dial.host, `${sshd.served.dial.port}`] } })]);
            assert.strictEqual(yield* ssh.run(host, listener), `${sshd.served.inside}\n`);
        }),
    );

    it.effect(
        'streams the input, output, errors, and exit of a command',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host] = yield* Effect.all([sshd.client, sshd.destination('streamed')]);
            const session = yield* ssh.exec(host, ['sh', '-c', 'cat; echo refused >&2'], { stdin: 'pipe' });
            yield* Effect.andThen(session.write(new TextEncoder().encode('sent\n')), session.eof);
            assert.deepStrictEqual(yield* Effect.all({ stdout: session.stdout.pipe(Stream.decodeText, Stream.mkString), stderr: session.stderr.pipe(Stream.decodeText, Stream.mkString), exit: session.exit }, { concurrency: 'unbounded' }), {
                stdout: 'sent\n',
                stderr: 'refused\n',
                exit: { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) },
            });
        }),
    );

    it.effect(
        'delivers a signal to a running command and reports the command ended by it',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host] = yield* Effect.all([sshd.client, sshd.destination('signaled')]);
            const session = yield* ssh.exec(host, ['sh', '-c', 'echo ready; exec sleep 60'], { stdin: 'pipe' });
            const lines = session.stdout.pipe(Stream.decodeText, Stream.splitLines);
            yield* Stream.runHead(lines);
            yield* session.signal('SIGTERM');
            assert.deepStrictEqual(yield* session.exit, { _tag: 'Signaled', signal: 'SIGTERM' });
        }),
    );

    it.effect(
        'resizes an allocated terminal before the command reads its next dimensions',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host] = yield* Effect.all([sshd.client, sshd.destination('terminal')]);
            const session = yield* ssh.exec(host, ['sh', '-c', 'stty size; read _; stty size'], { pty: { term: 'xterm-256color', cols: 100, rows: 35 }, stdin: 'pipe' });
            const first = yield* Deferred.make<string>();
            const lines = yield* session.stdout.pipe(
                Stream.decodeText,
                Stream.splitLines,
                Stream.map((line) => line.trim()),
                Stream.filter((line) => line !== ''),
                Stream.tap((line) => Deferred.succeed(first, line)),
                Stream.runCollect,
                Effect.forkChild,
            );
            yield* Deferred.await(first);
            yield* Effect.andThen(session.resize({ cols: 120, rows: 40 }), session.write(new TextEncoder().encode('\n')));
            assert.deepStrictEqual(yield* Effect.all([Fiber.join(lines), session.exit], { concurrency: 'unbounded' }), [['35 100', '40 120'], { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) }]);
        }),
    );

    it.effect(
        'runs the commands written to an interactive shell and reports its exit',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host] = yield* Effect.all([sshd.client, sshd.destination('shell')]);
            const session = yield* ssh.shell(host);
            yield* Effect.andThen(session.write(new TextEncoder().encode('echo alive\nexit 3\n')), session.eof);
            const [output, exit] = yield* Effect.all([session.stdout.pipe(Stream.decodeText, Stream.mkString), session.exit], { concurrency: 'unbounded' });
            assert.deepStrictEqual([output.split(/\r?\n/v).includes('alive'), exit], [true, { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(3) }]);
        }),
    );

    it.effect(
        'reports the process of a live shared connection, and none once it is terminated',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host] = yield* Effect.all([sshd.client, sshd.destination('terminated')]);
            yield* ssh.run(host, ['true']);
            const live = yield* ssh.status(host);
            yield* ssh.terminate(host);
            assert.deepStrictEqual([Option.isSome(live), yield* ssh.status(host)], [true, Option.none()]);
        }),
    );

    it.effect(
        'ends the shared connections of a scoped client with its scope',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const host = yield* sshd.destination('scoped');
            const ssh = yield* SshClient.makeScoped().pipe(
                Effect.tap((scoped) => scoped.run(host, ['true'])),
                Effect.scoped,
            );
            assert.deepStrictEqual(yield* ssh.status(host), Option.none());
        }),
    );

    it.effect.each([
        { label: 'in its working folder', command: (folder: string) => ChildProcess.make('pwd', [], { cwd: folder }), printed: (folder: string) => `${folder}\n` },
        { label: 'through a shell with its environment', command: (folder: string) => ChildProcess.make('printf "%s:%s" "$PWD" "$SENT"', { shell: true, cwd: folder, env: { SENT: 'sent' } }), printed: (folder: string) => `${folder}:sent` },
        { label: 'piping its output to another', command: () => ChildProcess.make('printf', ['alpha\nbeta\n']).pipe(ChildProcess.pipeTo(ChildProcess.make('grep', ['beta']))), printed: () => 'beta\n' },
        { label: 'piping its errors to another', command: () => ChildProcess.make('sh', ['-c', 'echo refused >&2; echo printed']).pipe(ChildProcess.pipeTo(ChildProcess.make('tr', ['a-z', 'A-Z']), { from: 'stderr' })), printed: () => 'REFUSED\n' },
        { label: 'ignoring its errors', command: () => ChildProcess.make('sh', ['-c', 'echo printed; echo refused >&2'], { stderr: 'ignore' }), printed: () => 'printed\n' },
        { label: 'through a sink over its output', command: () => ChildProcess.make('printf', ['sent'], { stdout: Sink.collect<Uint8Array>().pipe(Sink.map((chunks) => new TextEncoder().encode(new TextDecoder().decode(Bytes.concat(chunks)).toUpperCase()))) }), printed: () => 'SENT' },
    ])(
        'spawns a command on the remote host $label',
        Effect.fnUntraced(function* ({ command, printed }) {
            const sshd = yield* Sshd;
            const [{ ssh }, host, folder] = yield* Effect.all([sshd.client, sshd.destination('spawned'), sshd.scratch]);
            assert.strictEqual(yield* ssh.spawner(host).string(command(folder)), printed(folder));
        }),
    );

    it.effect(
        'serves the child process spawner of a layer from the remote host',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host] = yield* Effect.all([sshd.client, sshd.destination('layered')]);
            const handle = yield* ChildProcessSpawner.ChildProcessSpawner.use((spawner) => spawner.spawn(ChildProcess.make('sh', ['-c', 'hostname; exit 4']))).pipe(Effect.provide(ssh.spawnerLayer(host)));
            assert.deepStrictEqual(yield* Effect.all([handle.stdout.pipe(Stream.decodeText, Stream.mkString), handle.exitCode], { concurrency: 'unbounded' }), [`${sshd.name}\n`, 4]);
        }),
    );

    it.effect(
        'refuses to spawn a command asking for an extra descriptor as a bad argument',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host] = yield* Effect.all([sshd.client, sshd.destination('descriptors')]);
            const refused = yield* Effect.flip(ssh.spawner(host).exitCode(ChildProcess.make('true', [], { additionalFds: { fd3: { type: 'output' } } })));
            assert.strictEqual(PlatformError.isPlatformError(refused) && refused.reason._tag, 'BadArgument');
        }),
    );

    it.effect(
        'dials a port and a Unix socket the remote host reaches, and serves a local tunnel to that port',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, folder] = yield* Effect.all([sshd.client, sshd.destination('dialed'), sshd.scratch]);
            const port = yield* Effect.fromResult(Host.hostPortFromString(`127.0.0.1:${sshd.served.inside}`));
            const unix = `${folder}/sshd.sock`;
            yield* Effect.flatMap(Forward.remote(unix, `${sshd.served.dial.host}:${sshd.served.dial.port}`), (spec) => ssh.forward(host, spec));
            const tunnel = yield* ssh.tunnel(host, port);
            const greetings = yield* Effect.all([Effect.flatMap(ssh.dial(host, port), greeting), Effect.flatMap(ssh.dial(host, NetAddress.unixPathAddress(unix)), greeting), Effect.flatMap(makeNet({ host: Host.formatHost(tunnel.host), port: tunnel.port }), greeting)]);
            assert.deepStrictEqual(greetings, [Option.some(banner), Option.some(banner), Option.some(banner)]);
        }),
    );

    it.effect(
        'scans the host key a server offers',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            assert.include(yield* SshKey.scan(sshd.served.dial.host, { port: sshd.served.dial.port, types: ['ed25519'], timeout: Duration.seconds(5) }), sshd.trusted);
        }),
    );

    it.effect(
        'runs the concurrent first calls of two clients on one folder, and every call after them, over one connection',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh, folder }, host] = yield* Effect.all([sshd.client, sshd.destination('shared')]);
            const clients = [ssh, yield* SshClient.make(folder)] as const;
            const first = yield* Effect.forEach(callers, (index) => clients[index % 2 === 0 ? 0 : 1].run(host, connection), { concurrency: 'unbounded' });
            const later = yield* Effect.forEach(callers, (index) => clients[index % 2 === 0 ? 1 : 0].run(host, connection), { concurrency: 'unbounded' });
            assert.deepStrictEqual(Array.dedupe([...first, ...later]), [Array.headNonEmpty(first)]);
        }),
    );

    it.effect(
        'runs the calls of a second process on the folder over the connection of the first',
        Effect.fnUntraced(function* () {
            const [sshd, path] = yield* Effect.all([Sshd, Path.Path]);
            const [{ ssh, folder }, host] = yield* Effect.all([sshd.client, sshd.destination('process')]);
            const mine = yield* ssh.run(host, connection);
            const request = yield* Schema.encodeEffect(PeerRequest)({ folder, host, forward: Option.none(), calls: 4, remote: connection });
            const peer = yield* ChildProcess.make(process.execPath, [path.join(import.meta.dirname, 'second-client.ts'), request], { stdin: 'ignore', stderr: 'inherit' });
            assert.deepStrictEqual(yield* Effect.flatMap(firstLine(peer), Schema.decodeEffect(PeerRequest.response)), [mine, mine, mine, mine]);
        }),
    );

    it.effect(
        'fails the command a killed shared connection carried, and runs the concurrent calls after it over one new connection',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host] = yield* Effect.all([sshd.client, sshd.destination('killed')]);
            const running = yield* ssh.spawn(host, ['sh', '-c', 'echo "$SSH_CONNECTION"; exec cat']);
            const before = yield* firstLine(running);
            const pid = yield* Effect.flatMap(ssh.status(host), Effect.fromOption);
            yield* Effect.sync(() => process.kill(pid, 'SIGKILL'));
            const code = yield* running.exitCode;
            const after = yield* Effect.forEach(callers, () => ssh.run(host, connection), { concurrency: 'unbounded' });
            assert.deepStrictEqual([code, Array.dedupe(after).length, after.includes(`${before}\n`)], [255, 1, false]);
        }),
    );

    it.effect(
        'lets a running command finish after a stop request, and runs the next call over a new connection',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, folder] = yield* Effect.all([sshd.client, sshd.destination('stopped'), sshd.scratch]);
            yield* ssh.run(host, ['mkfifo', `${folder}/ready`, `${folder}/gate`]);
            const running = yield* Effect.forkScoped(ssh.run(host, ['sh', '-c', `echo "$SSH_CONNECTION" > ${folder}/ready; cat ${folder}/gate; echo finished`]));
            const before = yield* ssh.run(host, ['cat', `${folder}/ready`]);
            yield* ssh.stop(host);
            const after = yield* ssh.run(host, ['sh', '-c', `echo released > ${folder}/gate; echo "$SSH_CONNECTION"`]);
            assert.deepStrictEqual([yield* Fiber.join(running), after === before], ['released\nfinished\n', false]);
        }),
    );

    it.effect(
        'reports a command whose shared connection an exit request ended as unreachable, and runs the next call over a new connection',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, folder] = yield* Effect.all([sshd.client, sshd.destination('exited'), sshd.scratch]);
            yield* ssh.run(host, ['mkfifo', `${folder}/ready`, `${folder}/gate`]);
            const running = yield* ssh.run(host, ['sh', '-c', `echo "$SSH_CONNECTION" > ${folder}/ready; cat ${folder}/gate`]).pipe(Effect.flip, Effect.forkScoped);
            const before = yield* ssh.run(host, ['cat', `${folder}/ready`]);
            yield* ssh.terminate(host);
            const ended = yield* Fiber.join(running);
            const after = yield* ssh.run(host, ['sh', '-c', `: <> ${folder}/gate; echo "$SSH_CONNECTION"`]);
            assert.deepStrictEqual([Schema.is(SshError)(ended) && ended.reason._tag, after === before], ['Unreachable', false]);
        }),
    );
});
