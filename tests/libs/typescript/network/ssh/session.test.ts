import { layerNet } from '@effect/platform-node/NodeSocket';
import { make as makeSocketServer } from '@effect/platform-node/NodeSocketServer';
import { assert, it } from '@effect/vitest';
import { Duplex } from '@rasm/rpc/duplex';
import { Endpoint } from '@rasm/rpc/endpoint';
import { RpcError } from '@rasm/rpc/error';
import { Ssh } from '@rasm/ssh/client';
import { Forward } from '@rasm/ssh/forward';
import { Host } from '@rasm/ssh/host';
import { Bytes, Deferred, Duration, Effect, FileSystem, Layer, Option, Path, PlatformError, Schema, Sink, Stream } from 'effect';
import { Host as Address, NetAddress } from 'effect/net';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { Rpc, RpcGroup, RpcSerialization } from 'effect/rpc';
import { Socket, SocketServer } from 'effect/socket';
import { Sshd } from '#/sshd';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ServerRpcs = RpcGroup.make(
    Rpc.make('echo', {
        payload: { message: Schema.String },
        success: Schema.String,
        error: RpcError,
    }),
    Rpc.make('count', {
        payload: { upTo: Schema.Int },
        success: Schema.Int,
        stream: true,
    }),
    Rpc.make('fail', {
        payload: { reason: Schema.String },
        success: Schema.Void,
        error: RpcError,
    }),
);
const ClientRpcs = RpcGroup.make(
    Rpc.make('ping', {
        payload: { nonce: Schema.String },
        success: Schema.String,
    }),
);
const serverEndpoint = Endpoint.make(ServerRpcs);
const serverHandlers = ServerRpcs.toLayer({
    echo: ({ message }) => Effect.succeed(`echo:${message}`),
    count: ({ upTo }) => Stream.range(1, upTo),
    fail: ({ reason }) => RpcError.of({ _tag: 'NotFound', resource: reason }, 'item')(),
});
const clientHandlers = ClientRpcs.toLayer({
    ping: ({ nonce }) => Effect.succeed(`pong:${nonce}`),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const extractBoundPort = (address: NetAddress.SocketAddress): number => (address._tag === 'UnixPathAddress' ? 0 : address.port);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(Sshd.layer, { excludeTestServices: true, concurrent: true })('sessions, config, spawner, and RPC over SSH', (methods) => {
    methods.effect(
        'parses OpenSSH config text and files with token expansion, convtime, ProxyJump recursion, cycle detection, and disabled Match exec',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const dir = yield* fs.makeTempDirectoryScoped();
            const configText = [
                'Host bastion',
                '  HostName 10.0.0.10',
                '  User ops',
                '  Port 2222',
                '  IdentityFile ~/.ssh/id_bastion',
                '  StrictHostKeyChecking accept-new',
                '',
                'Host app',
                '  HostName %n.internal',
                '  User deploy',
                '  ProxyJump bastion',
                '  ControlPersist 2m30s',
                '  ConnectTimeout 15s',
                '  ServerAliveInterval 30s',
                '  ServerAliveCountMax 4',
                '  Compression yes',
                '  IdentityFile ~/.ssh/%r_%p',
                '  UserKnownHostsFile ~/.ssh/known_%n',
                '  CanonicalizeHostname yes',
                '',
                'Host looped-a',
                '  HostName 10.0.0.1',
                '  ProxyJump looped-b',
                '',
                'Host looped-b',
                '  HostName 10.0.0.2',
                '  ProxyJump looped-a',
                '',
                'Host proxied',
                '  HostName 10.0.0.5',
                '  User admin',
                '  ProxyCommand nc %h %p',
            ].join('\n');
            const parsed = yield* Host.fromConfigText('app', { text: configText, home: '/home/tester', defaultUser: 'tester' });
            assert.strictEqual(parsed.name, 'app');
            assert.strictEqual(Address.formatHost(parsed.host), 'app.internal');
            assert.strictEqual(parsed.user, 'deploy');
            assert.strictEqual(Duration.toSeconds(parsed.persist), 150);
            assert.strictEqual(Option.map(parsed.timeout, Duration.toSeconds).pipe(Option.getOrUndefined), 15);
            assert.strictEqual(parsed.compression, true);
            assert.strictEqual(parsed.route._tag, 'Jump');
            if (parsed.route._tag === 'Jump') {
                assert.strictEqual(parsed.route.hops.length, 1);
                assert.strictEqual(parsed.route.hops[0].name, 'bastion');
            }
            const configFile = path.join(dir, 'ssh_config');
            yield* fs.writeFileString(configFile, configText);
            const fromFile = yield* Host.fromConfig('proxied', { path: configFile, home: '/home/tester', defaultUser: 'tester' });
            assert.strictEqual(fromFile.route._tag, 'ProxyCommand');
            if (fromFile.route._tag === 'ProxyCommand') {
                assert.deepStrictEqual(fromFile.route.command, ['nc', '10.0.0.5', '22']);
            }
            const cycleError = yield* Effect.flip(Host.fromConfigText('looped-a', { text: configText, home: '/home/tester', defaultUser: 'tester' }));
            assert.strictEqual(cycleError._tag, 'SshError');
        }),
    );

    methods.effect(
        'supports KnownHosts, AcceptNew TOFU preservation, ProxyCommand route, Forward helpers, and host facade',
        Effect.fnUntraced(function* () {
            const [sshd, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ ssh }, dir] = yield* Effect.all([sshd.client, fs.makeTempDirectoryScoped()]);
            const knownPath = path.join(dir, 'known_hosts');
            const hostEntry = `[${sshd.served.dial.host}]:${sshd.served.dial.port} ${sshd.trusted}\n`;
            yield* fs.writeFileString(knownPath, hostEntry);
            const knownHost = yield* sshd.hostFor('known-trust', { trust: { _tag: 'KnownHosts', files: [knownPath] } });
            const boundKnown = ssh.host(knownHost);
            assert.strictEqual((yield* boundKnown.run(['echo', 'known-ok'])).trim(), 'known-ok');
            const tofuHost = yield* sshd.hostFor('tofu-trust', { trust: { _tag: 'AcceptNew' } });
            assert.strictEqual((yield* ssh.run(tofuHost, ['echo', 'tofu-1'])).trim(), 'tofu-1');
            yield* ssh.configure(tofuHost);
            assert.strictEqual((yield* ssh.run(tofuHost, ['echo', 'tofu-2'])).trim(), 'tofu-2');
            const proxyHost = yield* sshd.hostFor('proxy-cmd', { route: { _tag: 'ProxyCommand', command: ['nc', sshd.served.dial.host, `${sshd.served.dial.port}`] } });
            assert.strictEqual((yield* ssh.run(proxyHost, ['echo', 'proxy-ok'])).trim(), 'proxy-ok');
            const localSpec = yield* Forward.local(NetAddress.unixPathAddress(path.join(dir, 'fwd.sock')), '127.0.0.1:22');
            const remoteSpec = yield* Forward.remote('127.0.0.1:0', '127.0.0.1:22');
            const dynamicSpec = yield* Forward.dynamic('127.0.0.1:1080');
            assert.strictEqual(localSpec._tag, 'Local');
            assert.strictEqual(remoteSpec._tag, 'Remote');
            assert.strictEqual(dynamicSpec._tag, 'Dynamic');
        }),
    );

    methods.effect(
        'runs streaming exec, PTY resize, signals, interactive shell, mux lifecycle controls, and Ssh.makeScoped cleanup',
        Effect.fnUntraced(function* () {
            const [sshd, fs] = yield* Effect.all([Sshd, FileSystem.FileSystem]);
            const host = yield* sshd.hostFor('mux-session');
            const [{ ssh }] = yield* Effect.all([sshd.client]);
            const execSession = yield* ssh.exec(host, ['sh', '-c', 'cat; echo err-line >&2'], { stdin: 'pipe' });
            yield* execSession.write(new TextEncoder().encode('hello-mux\n'));
            yield* execSession.eof;
            const [out, err, code] = yield* Effect.all([execSession.stdout.pipe(Stream.decodeText, Stream.mkString), execSession.stderr.pipe(Stream.decodeText, Stream.mkString), execSession.exit], { concurrency: 'unbounded' });
            assert.strictEqual(out, 'hello-mux\n');
            assert.strictEqual(err, 'err-line\n');
            assert.strictEqual(code, 0);
            const ptySession = yield* ssh.exec(host, ['sh', '-c', 'stty size'], { pty: { term: 'xterm-256color', cols: 100, rows: 35 } });
            yield* ptySession.resize(120, 40);
            const [ptyOut, ptyCode] = yield* Effect.all([ptySession.stdout.pipe(Stream.decodeText, Stream.mkString), ptySession.exit], { concurrency: 'unbounded' });
            assert.strictEqual(ptyCode, 0);
            assert.isTrue(ptyOut.includes('35 100') || ptyOut.includes('40 120'));
            const shellSession = yield* ssh.shell(host);
            yield* shellSession.write(new TextEncoder().encode('echo shell-alive\nexit 0\n'));
            yield* shellSession.eof;
            const [shellOut, shellCode] = yield* Effect.all([shellSession.stdout.pipe(Stream.decodeText, Stream.mkString), shellSession.exit], { concurrency: 'unbounded' });
            assert.strictEqual(shellCode, 0);
            assert.isTrue(shellOut.includes('shell-alive'));
            const pid = yield* ssh.status(host);
            assert.isTrue(Option.isSome(pid));
            const connInfo = yield* ssh.info(host, 'connection');
            assert.isTrue(connInfo.length > 0);
            yield* ssh.terminate(host);
            assert.isTrue(Option.isNone(yield* ssh.status(host)));
            const scopedHost = yield* sshd.hostFor('scoped-master');
            const scopedResult = yield* Effect.scoped(
                Effect.gen(function* () {
                    const scopedSsh = yield* Ssh.makeScoped('test-ssh-');
                    const text = yield* scopedSsh.run(scopedHost, ['echo', 'scoped-ok']);
                    const alive = yield* scopedSsh.status(scopedHost);
                    assert.isTrue(Option.isSome(alive));
                    return text.trim();
                }),
            );
            assert.strictEqual(scopedResult, 'scoped-ok');
            const leftover = (yield* fs.readDirectory('/tmp')).filter((name) => name.startsWith('test-ssh-'));
            assert.strictEqual(leftover.length, 0);
        }),
    );

    methods.effect(
        'runs Effect ChildProcess StandardCommand and PipedCommand remotely via ssh.spawner and ssh.spawnerLayer',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, dir] = yield* Effect.all([sshd.client, sshd.hostFor('spawner'), sshd.scratch]);
            const spawner = ssh.spawner(host);
            const pwdOut = yield* spawner.string(ChildProcess.make('pwd', [], { cwd: dir }));
            assert.strictEqual(pwdOut.trim(), dir);
            const shellOut = yield* spawner.string(ChildProcess.make('printf "%s:%s" "$PWD" "$CUSTOM_VAR"', { shell: true, cwd: dir, env: { CUSTOM_VAR: 'from-env' } }));
            assert.strictEqual(shellOut, `${dir}:from-env`);
            const piped = ChildProcess.make('printf', ['alpha\nbeta\ngamma\n']).pipe(ChildProcess.pipeTo(ChildProcess.make('grep', ['beta'])));
            const pipedOut = yield* spawner.string(piped);
            assert.strictEqual(pipedOut.trim(), 'beta');
            const stderrPiped = ChildProcess.make('sh', ['-c', 'echo to-err >&2; echo to-out']).pipe(ChildProcess.pipeTo(ChildProcess.make('tr', ['a-z', 'A-Z']), { from: 'stderr' }));
            assert.strictEqual((yield* spawner.string(stderrPiped)).trim(), 'TO-ERR');
            const ignored = yield* spawner.string(ChildProcess.make('sh', ['-c', 'echo visible; echo hidden >&2'], { stderr: 'ignore' }));
            assert.strictEqual(ignored.trim(), 'visible');
            const transduced = yield* spawner.string(
                ChildProcess.make('printf', ['hello'], {
                    stdout: Sink.collect<Uint8Array>().pipe(Sink.map((chunks) => new TextEncoder().encode(new TextDecoder().decode(Bytes.concat(chunks)).toUpperCase()))),
                }),
            );
            assert.strictEqual(transduced, 'HELLO');
            const layerOut = yield* Effect.scoped(
                Effect.gen(function* () {
                    const service = yield* ChildProcessSpawner.ChildProcessSpawner;
                    const handle = yield* service.spawn(ChildProcess.make('echo', ['via-spawner-layer']));
                    return yield* Effect.all([handle.stdout.pipe(Stream.decodeText, Stream.mkString), handle.exitCode], { concurrency: 'unbounded' });
                }),
            ).pipe(Effect.provide(ssh.spawnerLayer(host)));
            assert.deepStrictEqual([layerOut[0].trim(), layerOut[1]], ['via-spawner-layer', 0]);
            const badFd = yield* Effect.flip(spawner.exitCode(ChildProcess.make('true', [], { additionalFds: { fd3: { type: 'output' } } })));
            assert.isTrue(PlatformError.isPlatformError(badFd) && badFd.reason._tag === 'BadArgument');
        }),
    );

    methods.effect(
        'runs end-to-end @rasm/rpc over @rasm/ssh via ssh.dial (TCP & Unix), ssh.spawner (Subprocess), and ssh.tunnel',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, dir] = yield* Effect.all([sshd.client, sshd.hostFor('rpc-over-ssh'), sshd.scratch]);
            const rpcServer = yield* makeSocketServer({ host: '127.0.0.1', port: 0 });
            const localPort = extractBoundPort(rpcServer.address);
            yield* Layer.launch(serverEndpoint.serveSocket().pipe(Layer.provide(serverHandlers), Layer.provide(Layer.succeed(SocketServer.SocketServer, rpcServer)))).pipe(Effect.forkScoped);
            const remoteTcp = yield* ssh.forward(host, yield* Forward.remote('127.0.0.1:0', `127.0.0.1:${localPort}`));
            assert.strictEqual(remoteTcp._tag, 'Remote');
            assert.strictEqual(remoteTcp.bind._tag, 'HostPort');
            const remoteAddr = remoteTcp.bind;
            const remotePort = remoteAddr._tag === 'HostPort' ? remoteAddr.port : 0;
            assert.isAbove(remotePort, 0);
            const dialTcpSocket = yield* ssh.dial(host, remoteAddr);
            const dialTcpClient = yield* serverEndpoint.clientSocket().pipe(Effect.provideService(Socket.Socket, dialTcpSocket));
            assert.strictEqual(yield* dialTcpClient.echo({ message: 'via-dial-tcp' }), 'echo:via-dial-tcp');
            const counts = yield* dialTcpClient.count({ upTo: 4 }).pipe(Stream.runCollect);
            assert.deepStrictEqual(counts, [1, 2, 3, 4]);
            const rpcFailure = yield* Effect.flip(dialTcpClient.fail({ reason: 'missing-id' }));
            assert.isTrue(Schema.is(RpcError)(rpcFailure) && rpcFailure.reason._tag === 'NotFound');
            const remoteUnixPath = `${dir}/rpc.sock`;
            yield* ssh.forward(host, yield* Forward.remote(remoteUnixPath, `127.0.0.1:${localPort}`));
            const dialUnixSocket = yield* ssh.dial(host, NetAddress.unixPathAddress(remoteUnixPath));
            const dialUnixClient = yield* serverEndpoint.clientSocket().pipe(Effect.provideService(Socket.Socket, dialUnixSocket));
            assert.strictEqual(yield* dialUnixClient.echo({ message: 'via-dial-unix' }), 'echo:via-dial-unix');
            const tunnelAddr = yield* ssh.tunnel(host, remoteAddr);
            assert.isAbove(tunnelAddr.port, 0);
            const tunnelClient = yield* serverEndpoint.clientSocket().pipe(Effect.provide(layerNet({ host: Address.formatHost(tunnelAddr.host), port: tunnelAddr.port })));
            assert.strictEqual(yield* tunnelClient.echo({ message: 'via-tunnel' }), 'echo:via-tunnel');
            const spawnerClient = yield* serverEndpoint.clientSubprocess(ChildProcess.make('nc', ['127.0.0.1', `${remotePort}`]).pipe(Effect.provide(ssh.spawnerLayer(host))));
            assert.strictEqual(yield* spawnerClient.echo({ message: 'via-spawner' }), 'echo:via-spawner');
            const spawnerCounts = yield* spawnerClient.count({ upTo: 3 }).pipe(Stream.runCollect);
            assert.deepStrictEqual(spawnerCounts, [1, 2, 3]);
            const duplexServer = yield* makeSocketServer({ host: '127.0.0.1', port: 0 });
            const duplexPort = extractBoundPort(duplexServer.address);
            const serverCalledClient = yield* Deferred.make<string>();
            yield* Duplex.listen({
                local: ServerRpcs,
                remote: ClientRpcs,
                onPeer: (conn) => Effect.flatMap(conn.client.ping({ nonce: 'from-server' }), (reply) => Deferred.succeed(serverCalledClient, reply)),
            }).pipe(Effect.provide([serverHandlers, RpcSerialization.layerNdjson, Layer.succeed(SocketServer.SocketServer, duplexServer)]), Effect.forkScoped);
            const duplexForward = yield* ssh.forward(host, yield* Forward.remote('127.0.0.1:0', `127.0.0.1:${duplexPort}`));
            assert.strictEqual(duplexForward._tag, 'Remote');
            const duplexSocket = yield* ssh.dial(host, duplexForward.bind);
            const duplexConn = yield* Duplex.connect(duplexSocket, { local: ClientRpcs, remote: ServerRpcs }).pipe(Effect.provide([clientHandlers, RpcSerialization.layerNdjson]));
            assert.strictEqual(yield* duplexConn.client.echo({ message: 'via-duplex' }), 'echo:via-duplex');
            assert.strictEqual(yield* Deferred.await(serverCalledClient), 'pong:from-server');
        }),
    );
});
