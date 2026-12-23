import { connect, type NetConnectOpts } from 'node:net';
import process from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { make } from '@effect/platform-node/NodeSocketServer';
import { fromReadable } from '@effect/platform-node/NodeStream';
import { assert, it } from '@effect/vitest';
import { SshError } from '@rasm/ssh/errors';
import { Forward } from '@rasm/ssh/forward';
import { Deferred, Effect, Exit, Fiber, FileSystem, Option, Path, Predicate, Result, Schema, Scope, Stream, Struct } from 'effect';
import { Host, NetAddress } from 'effect/net';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { PeerRequest } from '#/second-client';
import { Sshd } from '#/sshd';

// --- [OPERATIONS] ----------------------------------------------------------------------

const opened = Effect.fnUntraced(function* (options: NetConnectOpts, sent: Uint8Array = new Uint8Array()) {
    const first = yield* Deferred.make<Option.Option<string>>();
    const answers = fromReadable({
        evaluate: () => {
            const socket = connect(options);
            socket.write(sent);
            return socket;
        },
    });
    const read = Stream.runForEach(answers, (chunk) => Deferred.succeed(first, Option.some(new TextDecoder('latin1').decode(chunk))));
    const closed = yield* read.pipe(Effect.matchEffect({ onSuccess: () => Deferred.succeed(first, Option.some('')), onFailure: () => Deferred.succeed(first, Option.none()) }), Effect.forkScoped);
    return { first: yield* Deferred.await(first), closed: Fiber.join(closed) };
});
const probe = (options: NetConnectOpts, sent?: Uint8Array) => Effect.map(opened(options, sent), Struct.get('first')).pipe(Effect.scoped);
const hasBanner = (banner: Option.Option<string>) => Option.exists(banner, (text) => text.startsWith('SSH-2.0-'));

// --- [FIXTURES] ------------------------------------------------------------------------

const socks = { greeting: Uint8Array.fromHex('050100'), accepted: '\u0005\u0000' };

const loopback = (port: number) => Host.hostPortUnsafe(NetAddress.ipv4Loopback, port);

// --- [TESTS] ---------------------------------------------------------------------------

Sshd.describe('SshClient forwarding', (client) => {
    client.effect(
        'forwards a local port to an address the server dials, and stops listening on it with its scope',
        Effect.fnUntraced(function* () {
            const running = yield* Sshd;
            const [{ ssh, host }, free] = yield* Effect.all([running.client('local'), Effect.map(running.unbound, loopback)]);
            const at = { host: Host.formatHost(free.host), port: free.port };
            const open = yield* ssh.forward(host, yield* Forward.local(free, loopback(running.served.inside))).pipe(Effect.andThen(probe(at)), Effect.scoped);
            assert.deepStrictEqual([hasBanner(open), yield* probe(at)], [true, Option.none()]);
        }),
    );

    client.effect(
        'serves SOCKS on a dynamic forward, and stops serving with its scope',
        Effect.fnUntraced(function* () {
            const running = yield* Sshd;
            const [{ ssh, host }, free] = yield* Effect.all([running.client('dynamic'), Effect.map(running.unbound, loopback)]);
            const at = { host: Host.formatHost(free.host), port: free.port };
            const open = yield* ssh.forward(host, yield* Forward.dynamic(free)).pipe(Effect.andThen(probe(at, socks.greeting)), Effect.scoped);
            assert.deepStrictEqual([open, yield* probe(at, socks.greeting)], [Option.some(socks.accepted), Option.none()]);
        }),
    );

    client.effect(
        'forwards a remote port the server allocates for port 0 to an address this machine dials, and ends it with its scope',
        Effect.fnUntraced(function* () {
            const [running, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ ssh, host }, folder, scope] = yield* Effect.all([running.client('remote'), fs.makeTempDirectoryScoped(), Effect.flatMap(Effect.scope, Scope.fork)]);
            const local = yield* make({ host: NetAddress.formatIp(NetAddress.ipv4Loopback), port: 0 });
            const { port } = yield* Effect.fromOption(Option.liftPredicate(local.address, NetAddress.isInetAddress));
            yield* local
                .run((socket) =>
                    Effect.andThen(socket.reader, socket.writer).pipe(
                        Effect.flatMap((writer) => writer.write(host.name)),
                        Effect.scoped,
                    ),
                )
                .pipe(Effect.forkScoped);
            const remote = yield* Forward.remote(loopback(0), loopback(port));
            const { bind } = yield* Scope.provide(ssh.forward(host, remote), scope);
            const through = { path: path.join(folder, 'through') };
            yield* ssh.forward(host, yield* Forward.local(through.path, bind));
            const open = yield* probe(through);
            yield* Scope.close(scope, Exit.void);
            assert.deepStrictEqual(open, Option.some(host.name));
            assert.isFalse(Option.exists(yield* probe(through), (text) => text.length > 0));
        }),
    );

    client.effect(
        'refuses a local forward on a port a live forward binds',
        Effect.fnUntraced(function* () {
            const running = yield* Sshd;
            const [{ ssh, host }, free] = yield* Effect.all([running.client('bound'), running.unbound]);
            const bound = yield* ssh.forward(host, yield* Forward.local(loopback(free), loopback(running.served.inside)));
            const refused = yield* Effect.flip(ssh.forward(host, bound));
            assert.strictEqual(Schema.is(SshError)(refused) && refused.reason._tag, 'Refused');
        }),
    );

    client.effect(
        'ends the forward of a killed process, and the connections it carried, with that process',
        Effect.fnUntraced(function* () {
            const [running, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ folder, host }, made] = yield* Effect.all([running.client('owned'), fs.makeTempDirectoryScoped()]);
            const at = { path: path.join(made, 'bound') };
            const request = yield* Schema.encodeEffect(PeerRequest)({ folder, host, forward: Option.some(yield* Forward.local(at.path, loopback(running.served.inside))), calls: 1, remote: ['true'] });
            const peer = yield* ChildProcess.make(process.execPath, [path.join(import.meta.dirname, 'second-client.ts'), request], { stdin: 'ignore', stderr: 'inherit' });
            yield* peer.stdout.pipe(Stream.decodeText, Stream.splitLines, Stream.runHead, Effect.flatMap(Effect.fromOption));
            const open = yield* opened(at);
            yield* peer.kill({ killSignal: 'SIGKILL' });
            yield* open.closed;
            assert.deepStrictEqual([hasBanner(open.first), yield* probe(at)], [true, Option.none()]);
        }),
    );
});

it.layer(layer, { excludeTestServices: true })('Forward', (schema) => {
    schema.effect.each([
        { _tag: 'Remote', flag: '-R', ends: ['127.0.0.1:0', '127.0.0.1:22'], accepted: true },
        { _tag: 'Local', flag: '-L', ends: ['127.0.0.1:0', '127.0.0.1:22'], accepted: false },
        { _tag: 'Local', flag: '-L', ends: ['127.0.0.1:1', '127.0.0.1:22'], accepted: true },
        { _tag: 'Local', flag: '-L', ends: ['127.0.0.1:4022', '127.0.0.1:0'], accepted: false },
        { _tag: 'Remote', flag: '-R', ends: ['127.0.0.1:4022', '127.0.0.1:0'], accepted: false },
        { _tag: 'Dynamic', flag: '-D', ends: ['127.0.0.1:0'], accepted: false },
        { _tag: 'Dynamic', flag: '-D', ends: ['127.0.0.1:1'], accepted: true },
    ] as const)(
        'decides a $_tag forward over $ends as the OpenSSH client does, which takes port 0 only for a remote bind',
        Effect.fnUntraced(function* ({ _tag, flag, ends: [bind, target], accepted }) {
            const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
            const taken = yield* spawner.exitCode(ChildProcess.make('ssh', ['-F', 'none', '-G', flag, [bind, target].filter(Predicate.isNotUndefined).join(':'), 'somehost'], { stdin: 'ignore' }));
            const decoded = Schema.decodeUnknownResult(Forward)({ _tag, bind, connect: target });
            assert.deepStrictEqual([taken === 0, Result.isSuccess(decoded)], [accepted, accepted]);
        }),
    );
});
