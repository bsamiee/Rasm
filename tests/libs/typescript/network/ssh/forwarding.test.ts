import { BoundSocket } from 'node:net';
import process from 'node:process';
import { make } from '@effect/platform-node/NodeSocketServer';
import { assert, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { Forward } from '@rasm/ssh/forward';
import { Bytes, Cause, Deferred, Effect, Exit, FileSystem, Option, Path, Predicate, Schema, Scope } from 'effect';
import { NetAddress } from 'effect/net';
import { ChildProcess } from 'effect/process';
import { PeerRequest } from '#/peer';
import { Sshd } from '#/sshd';

// --- [CONSTANTS] -----------------------------------------------------------------------

const banner = 'SSH-2.0-';
const socks = { greeting: Uint8Array.fromHex('050100'), accepted: '\u0005\u0000' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const freePort = Effect.acquireDisposable(Effect.sync(() => new BoundSocket({ host: '127.0.0.1' }))).pipe(
    Effect.map((socket) => socket.address().port),
    Effect.scoped,
);
const readBanner = Option.map((text: string) => text.slice(0, banner.length));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(Sshd.layer, { excludeTestServices: true, concurrent: true })('forwarding', (methods) => {
    methods.effect(
        'forwards a local port to an address the server dials, and stops listening on it with its scope',
        Effect.fnUntraced(function* () {
            const running = yield* Sshd;
            const [{ ssh }, host, free] = yield* Effect.all([running.client, running.hostFor('local'), freePort]);
            const at = { host: '127.0.0.1', port: free };
            const open = yield* ssh.forward(host, yield* Forward.local(`127.0.0.1:${free}`, `127.0.0.1:${running.served.inside}`)).pipe(Effect.andThen(Sshd.probe(at)), Effect.scoped);
            assert.deepStrictEqual([readBanner(open), yield* Sshd.probe(at)], [Option.some(banner), Option.none()]);
        }),
    );

    methods.effect(
        'serves SOCKS on a dynamic forward, and stops serving with its scope',
        Effect.fnUntraced(function* () {
            const running = yield* Sshd;
            const [{ ssh }, host, free] = yield* Effect.all([running.client, running.hostFor('dynamic'), freePort]);
            const at = { host: '127.0.0.1', port: free };
            const open = yield* ssh.forward(host, yield* Forward.dynamic(`127.0.0.1:${free}`)).pipe(Effect.andThen(Sshd.probe(at, socks.greeting)), Effect.scoped);
            assert.deepStrictEqual([open, yield* Sshd.probe(at, socks.greeting)], [Option.some(socks.accepted), Option.none()]);
        }),
    );

    methods.effect(
        'forwards a remote port the server allocates for port 0 to an address this machine dials, and ends it with its scope',
        Effect.fnUntraced(function* () {
            const [running, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ ssh }, host, folder, scope] = yield* Effect.all([running.client, running.hostFor('remote'), fs.makeTempDirectoryScoped(), Effect.flatMap(Effect.scope, Scope.fork)]);
            const remote = yield* Forward.remote('127.0.0.1:0', `${running.served.dial.host}:${running.served.dial.port}`);
            const { bind } = yield* Scope.provide(ssh.forward(host, remote), scope);
            const through = { path: path.join(folder, 'through') };
            yield* ssh.forward(host, yield* Forward.local(through.path, bind));
            const open = yield* Sshd.probe(through);
            yield* Scope.close(scope, Exit.void);
            assert.deepStrictEqual([readBanner(open), (yield* Sshd.probe(through)).pipe(readBanner, Option.contains(banner))], [Option.some(banner), false]);
        }),
    );

    methods.effect(
        'carries request and response bytes across a local and remote forward',
        Effect.fnUntraced(function* () {
            const [running, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ ssh }, host, folder, server] = yield* Effect.all([running.client, running.hostFor('payload'), fs.makeTempDirectoryScoped(), make({ host: '127.0.0.1', port: 0 })]);
            assertTrue(NetAddress.isInetAddress(server.address));
            const received = yield* Deferred.make<Uint8Array>();
            yield* server
                .run(
                    Effect.fnUntraced(function* (socket) {
                        const [reader, writer] = yield* Effect.all([socket.reader, socket.writer]);
                        const chunks = yield* reader.pull;
                        assertTrue(chunks.every(Predicate.isUint8Array));
                        yield* Deferred.succeed(received, Bytes.concat(chunks));
                        yield* writer.write(Uint8Array.of(0x53));
                    }, Effect.scoped),
                )
                .pipe(Effect.forkScoped);
            const remote = yield* ssh.forward(host, yield* Forward.remote('127.0.0.1:0', `127.0.0.1:${server.address.port}`));
            const local = path.join(folder, 'payload');
            yield* ssh.forward(host, yield* Forward.local(local, remote.bind));
            const response = yield* Sshd.probe({ path: local }, Uint8Array.of(0x17));
            assert.deepStrictEqual([yield* Deferred.await(received), response], [Uint8Array.of(0x17), Option.some('S')]);
        }),
    );

    methods.effect(
        'refuses a local forward on a port a live forward binds',
        Effect.fnUntraced(function* () {
            const running = yield* Sshd;
            const [{ ssh }, host, free] = yield* Effect.all([running.client, running.hostFor('bound'), freePort]);
            const bound = yield* ssh.forward(host, yield* Forward.local(`127.0.0.1:${free}`, `127.0.0.1:${running.served.inside}`));
            assert.strictEqual(yield* Sshd.classify(ssh.forward(host, bound)), 'Refused');
        }),
    );

    methods.effect(
        'ends the forward of a killed process, and the connections it carried, with that process',
        Effect.fnUntraced(function* () {
            const [running, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ folder }, host, made] = yield* Effect.all([running.client, running.hostFor('owned'), fs.makeTempDirectoryScoped()]);
            const at = { path: path.join(made, 'bound') };
            const request = yield* Schema.encodeEffect(PeerRequest)({ folder, host, forward: Option.some(yield* Forward.local(at.path, `127.0.0.1:${running.served.inside}`)), calls: 1, remote: ['true'] });
            const peer = yield* ChildProcess.make(process.execPath, [path.join(import.meta.dirname, 'peer.ts'), request], { stdin: 'ignore', stderr: 'inherit' });
            yield* Sshd.readLine(peer, 'the forwarding process');
            const open = yield* Sshd.openProbe(at);
            yield* peer.kill({ killSignal: 'SIGKILL' });
            yield* Effect.timeoutOrElse(open.closed, { duration: '10 seconds', orElse: () => Effect.fail(new Cause.UnknownError(undefined, 'a connection the killed process forwarded stays open')) });
            assert.deepStrictEqual([readBanner(open.first), yield* Sshd.probe(at)], [Option.some(banner), Option.none()]);
        }),
    );
});
