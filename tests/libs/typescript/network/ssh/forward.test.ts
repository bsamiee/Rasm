import { BoundSocket } from 'node:net';
import process from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { Forward } from '@rasm/ssh/forward';
import { Cause, Effect, Exit, FileSystem, Option, Path, Predicate, Result, Schema, Scope } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { PeerRequest } from '#/second-client';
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

Sshd.describe('forwarding', (methods) => {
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
            const peer = yield* ChildProcess.make(process.execPath, [path.join(import.meta.dirname, 'second-client.ts'), request], { stdin: 'ignore', stderr: 'inherit' });
            yield* Sshd.readLine(peer, 'the forwarding process');
            const open = yield* Sshd.openProbe(at);
            yield* peer.kill({ killSignal: 'SIGKILL' });
            yield* Effect.timeoutOrElse(open.closed, { duration: '10 seconds', orElse: () => Effect.fail(new Cause.UnknownError(undefined, 'a connection the killed process forwarded stays open')) });
            assert.deepStrictEqual([readBanner(open.first), yield* Sshd.probe(at)], [Option.some(banner), Option.none()]);
        }),
    );
});

it.layer(layer, { excludeTestServices: true })('forward schema', (methods) => {
    methods.effect.each([
        { flag: '-R', ends: ['127.0.0.1:0', '127.0.0.1:22'], accepted: true },
        { flag: '-L', ends: ['127.0.0.1:0', '127.0.0.1:22'], accepted: false },
        { flag: '-L', ends: ['127.0.0.1:1', '127.0.0.1:22'], accepted: true },
        { flag: '-L', ends: ['127.0.0.1:4022', '127.0.0.1:0'], accepted: false },
        { flag: '-R', ends: ['127.0.0.1:4022', '127.0.0.1:0'], accepted: false },
        { flag: '-D', ends: ['127.0.0.1:0'], accepted: false },
        { flag: '-D', ends: ['127.0.0.1:1'], accepted: true },
    ] as const)(
        'decides the forward %j as the OpenSSH client does, which takes port 0 only for a remote bind',
        Effect.fnUntraced(function* ({ flag, ends: [bind, connect], accepted }) {
            const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
            const taken = yield* spawner.exitCode(ChildProcess.make('ssh', ['-F', 'none', '-G', flag, [bind, connect].filter(Predicate.isNotUndefined).join(':'), 'somehost'], { stdin: 'ignore' }));
            const decoded = Schema.decodeUnknownResult(Forward)({ _tag: { '-L': 'Local', '-R': 'Remote', '-D': 'Dynamic' }[flag], bind, connect });
            assert.deepStrictEqual([taken === 0, Result.isSuccess(decoded)], [accepted, accepted]);
        }),
    );
});
