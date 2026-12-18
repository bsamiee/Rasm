import { connect, type NetConnectOpts } from 'node:net';
import process from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { fromReadable } from '@effect/platform-node/NodeStream';
import { assert, it } from '@effect/vitest';
import { SshError } from '@rasm/ssh/errors';
import { Forward } from '@rasm/ssh/forward';
import { Deferred, Effect, Exit, Fiber, FileSystem, Option, Path, Predicate, Result, Schema, Scope, Stream, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { PeerRequest } from '#/second-client';
import { Sshd } from '#/sshd';

// --- [CONSTANTS] -----------------------------------------------------------------------

const banner = 'SSH-2.0-';
const socks = { greeting: Uint8Array.fromHex('050100'), accepted: '\u0005\u0000' };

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
const readBanner = Option.map((text: string) => text.slice(0, banner.length));

// --- [TESTS] ---------------------------------------------------------------------------

Sshd.describe('SshClient forwarding', (client) => {
    client.effect(
        'forwards a local port to an address the server dials, and stops listening on it with its scope',
        Effect.fnUntraced(function* () {
            const running = yield* Sshd;
            const [{ ssh }, host, free] = yield* Effect.all([running.client, running.destination('local'), running.unbound]);
            const at = { host: '127.0.0.1', port: free };
            const open = yield* ssh.forward(host, yield* Forward.local(`127.0.0.1:${free}`, `127.0.0.1:${running.served.inside}`)).pipe(Effect.andThen(probe(at)), Effect.scoped);
            assert.deepStrictEqual([readBanner(open), yield* probe(at)], [Option.some(banner), Option.none()]);
        }),
    );

    client.effect(
        'serves SOCKS on a dynamic forward, and stops serving with its scope',
        Effect.fnUntraced(function* () {
            const running = yield* Sshd;
            const [{ ssh }, host, free] = yield* Effect.all([running.client, running.destination('dynamic'), running.unbound]);
            const at = { host: '127.0.0.1', port: free };
            const open = yield* ssh.forward(host, yield* Forward.dynamic(`127.0.0.1:${free}`)).pipe(Effect.andThen(probe(at, socks.greeting)), Effect.scoped);
            assert.deepStrictEqual([open, yield* probe(at, socks.greeting)], [Option.some(socks.accepted), Option.none()]);
        }),
    );

    client.effect(
        'forwards a remote port the server allocates for port 0 to an address this machine dials, and ends it with its scope',
        Effect.fnUntraced(function* () {
            const [running, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ ssh }, host, folder, scope] = yield* Effect.all([running.client, running.destination('remote'), fs.makeTempDirectoryScoped(), Effect.flatMap(Effect.scope, Scope.fork)]);
            const remote = yield* Forward.remote('127.0.0.1:0', `${running.served.dial.host}:${running.served.dial.port}`);
            const { bind } = yield* Scope.provide(ssh.forward(host, remote), scope);
            const through = { path: path.join(folder, 'through') };
            yield* ssh.forward(host, yield* Forward.local(through.path, bind));
            const open = yield* probe(through);
            yield* Scope.close(scope, Exit.void);
            assert.deepStrictEqual([readBanner(open), (yield* probe(through)).pipe(readBanner, Option.contains(banner))], [Option.some(banner), false]);
        }),
    );

    client.effect(
        'refuses a local forward on a port a live forward binds',
        Effect.fnUntraced(function* () {
            const running = yield* Sshd;
            const [{ ssh }, host, free] = yield* Effect.all([running.client, running.destination('bound'), running.unbound]);
            const bound = yield* ssh.forward(host, yield* Forward.local(`127.0.0.1:${free}`, `127.0.0.1:${running.served.inside}`));
            const refused = yield* Effect.flip(ssh.forward(host, bound));
            assert.strictEqual(Schema.is(SshError)(refused) && refused.reason._tag, 'Refused');
        }),
    );

    client.effect(
        'ends the forward of a killed process, and the connections it carried, with that process',
        Effect.fnUntraced(function* () {
            const [running, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ folder }, host, made] = yield* Effect.all([running.client, running.destination('owned'), fs.makeTempDirectoryScoped()]);
            const at = { path: path.join(made, 'bound') };
            const request = yield* Schema.encodeEffect(PeerRequest)({ folder, host, forward: Option.some(yield* Forward.local(at.path, `127.0.0.1:${running.served.inside}`)), calls: 1, remote: ['true'] });
            const peer = yield* ChildProcess.make(process.execPath, [path.join(import.meta.dirname, 'second-client.ts'), request], { stdin: 'ignore', stderr: 'inherit' });
            yield* peer.stdout.pipe(Stream.decodeText, Stream.splitLines, Stream.runHead, Effect.flatMap(Effect.fromOption));
            const open = yield* opened(at);
            yield* peer.kill({ killSignal: 'SIGKILL' });
            yield* open.closed;
            assert.deepStrictEqual([readBanner(open.first), yield* probe(at)], [Option.some(banner), Option.none()]);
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
