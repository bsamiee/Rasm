import { layerNet } from '@effect/platform-node/NodeSocket';
import { make } from '@effect/platform-node/NodeSocketServer';
import { assert, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { Endpoint } from '@rasm/rpc/endpoint';
import { RpcError } from '@rasm/rpc/errors';
import { Duplex } from '@rasm/rpc/transport/duplex';
import { Forward } from '@rasm/ssh/forward';
import { Deferred, Effect, Layer, Schema, Stream } from 'effect';
import { Host, NetAddress } from 'effect/net';
import { ChildProcess } from 'effect/process';
import { Rpc, RpcGroup, RpcSerialization } from 'effect/rpc';
import { Socket, SocketServer } from 'effect/socket';
import { layerSshd, Sshd } from '#/sshd';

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
    fail: ({ reason }) => RpcError.of({ _tag: 'NotFound', resource: reason }, 'item'),
});
const clientHandlers = ClientRpcs.toLayer({
    ping: ({ nonce }) => Effect.succeed(`pong:${nonce}`),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(layerSshd, { excludeTestServices: true, concurrent: true })('RPC over SSH', (methods) => {
    methods.effect(
        'runs end-to-end @rasm/rpc over @rasm/ssh via ssh.dial (TCP & Unix), ssh.spawner (Subprocess), and ssh.tunnel',
        Effect.fnUntraced(function* () {
            const sshd = yield* Sshd;
            const [{ ssh }, host, dir] = yield* Effect.all([sshd.client, sshd.hostFor('rpc-over-ssh'), sshd.scratch]);
            const rpcServer = yield* make({ host: '127.0.0.1', port: 0 });
            assertTrue(NetAddress.isInetAddress(rpcServer.address), 'the RPC socket must bind to an IP address');
            const localPort = rpcServer.address.port;
            yield* Layer.launch(serverEndpoint.serveSocket().pipe(Layer.provide(serverHandlers), Layer.provide(Layer.succeed(SocketServer.SocketServer, rpcServer)))).pipe(Effect.forkScoped);
            const remoteTcp = yield* ssh.forward(host, yield* Forward.remote('127.0.0.1:0', `127.0.0.1:${localPort}`));
            assert.strictEqual(remoteTcp._tag, 'Remote');
            const { bind } = remoteTcp;
            assertTrue(Host.isHostPort(bind), 'the remote TCP forward must bind to a host and port');
            assert.isAbove(bind.port, 0);
            const dialTcpSocket = yield* ssh.dial(host, bind);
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
            const tunnelAddr = yield* ssh.tunnel(host, bind);
            assert.isAbove(tunnelAddr.port, 0);
            const tunnelClient = yield* serverEndpoint.clientSocket().pipe(Effect.provide(layerNet({ host: Host.formatHost(tunnelAddr.host), port: tunnelAddr.port })));
            assert.strictEqual(yield* tunnelClient.echo({ message: 'via-tunnel' }), 'echo:via-tunnel');
            const spawnerClient = yield* serverEndpoint.clientSubprocess(ChildProcess.make('nc', ['127.0.0.1', `${bind.port}`]).pipe(Effect.provide(ssh.spawnerLayer(host))));
            assert.strictEqual(yield* spawnerClient.echo({ message: 'via-spawner' }), 'echo:via-spawner');
            const spawnerCounts = yield* spawnerClient.count({ upTo: 3 }).pipe(Stream.runCollect);
            assert.deepStrictEqual(spawnerCounts, [1, 2, 3]);
            const duplexServer = yield* make({ host: '127.0.0.1', port: 0 });
            assertTrue(NetAddress.isInetAddress(duplexServer.address), 'the duplex socket must bind to an IP address');
            const serverCalledClient = yield* Deferred.make<string>();
            yield* Duplex.listen({
                local: ServerRpcs,
                remote: ClientRpcs,
                onPeer: (conn) => Effect.flatMap(conn.client.ping({ nonce: 'from-server' }), (reply) => Deferred.succeed(serverCalledClient, reply)),
            }).pipe(Effect.provide([serverHandlers, RpcSerialization.layerNdjson, Layer.succeed(SocketServer.SocketServer, duplexServer)]), Effect.forkScoped);
            const duplexForward = yield* ssh.forward(host, yield* Forward.remote('127.0.0.1:0', `127.0.0.1:${duplexServer.address.port}`));
            assert.strictEqual(duplexForward._tag, 'Remote');
            const duplexSocket = yield* ssh.dial(host, duplexForward.bind);
            const duplexConn = yield* Duplex.connect(duplexSocket, { local: ClientRpcs, remote: ServerRpcs }).pipe(Effect.provide([clientHandlers, RpcSerialization.layerNdjson]));
            assert.strictEqual(yield* duplexConn.client.echo({ message: 'via-duplex' }), 'echo:via-duplex');
            assert.strictEqual(yield* Deferred.await(serverCalledClient), 'pong:from-server');
        }),
    );
});
