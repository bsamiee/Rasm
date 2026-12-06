import { BoundSocket } from 'node:net';
import process from 'node:process';
import { assert, it } from '@effect/vitest';
import { Forward } from '@rasm/ssh/forward';
import { Cause, Effect, Exit, FileSystem, Option, Path, Schema, Scope } from 'effect';
import { ChildProcess } from 'effect/process';
import { PeerRequest } from '#/peer';
import { classify, openProbe, probe, readLine, Sshd, served } from '#/sshd';

// --- [CONSTANTS] -----------------------------------------------------------------------

const banner = 'SSH-2.0-';
const socks = { greeting: Uint8Array.fromHex('050100'), accepted: '\u0005\u0000' };
const sshd = `127.0.0.1:${served}`;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeForward = Schema.decodeEffect(Forward);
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
            const open = yield* ssh.forward(host, yield* decodeForward({ _tag: 'Local', bind: `127.0.0.1:${free}`, connect: sshd })).pipe(Effect.andThen(probe(at)), Effect.scoped);
            assert.deepStrictEqual([readBanner(open), yield* probe(at)], [Option.some(banner), Option.none()]);
        }),
    );

    methods.effect(
        'serves SOCKS on a dynamic forward, and stops serving with its scope',
        Effect.fnUntraced(function* () {
            const running = yield* Sshd;
            const [{ ssh }, host, free] = yield* Effect.all([running.client, running.hostFor('dynamic'), freePort]);
            const at = { host: '127.0.0.1', port: free };
            const open = yield* ssh.forward(host, yield* decodeForward({ _tag: 'Dynamic', bind: `127.0.0.1:${free}` })).pipe(Effect.andThen(probe(at, socks.greeting)), Effect.scoped);
            assert.deepStrictEqual([open, yield* probe(at, socks.greeting)], [Option.some(socks.accepted), Option.none()]);
        }),
    );

    methods.effect(
        'forwards a remote port the server allocates for port 0 to an address this machine dials, and ends it with its scope',
        Effect.fnUntraced(function* () {
            const [running, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ ssh }, host, folder, scope] = yield* Effect.all([running.client, running.hostFor('remote'), fs.makeTempDirectoryScoped(), Effect.flatMap(Effect.scope, Scope.fork)]);
            const remote = yield* decodeForward({ _tag: 'Remote', bind: '127.0.0.1:0', connect: `${running.served.dial.host}:${running.served.dial.port}` });
            const { bind } = yield* ssh.forward(host, remote).pipe(Scope.provide(scope), Effect.flatMap(Schema.encodeEffect(Forward)));
            const through = { path: path.join(folder, 'through') };
            yield* ssh.forward(host, yield* decodeForward({ _tag: 'Local', bind: through.path, connect: bind }));
            const open = yield* probe(through);
            yield* Scope.close(scope, Exit.void);
            assert.deepStrictEqual([readBanner(open), (yield* probe(through)).pipe(readBanner, Option.contains(banner))], [Option.some(banner), false]);
        }),
    );

    methods.effect(
        'refuses a local forward on a port a live forward binds',
        Effect.fnUntraced(function* () {
            const running = yield* Sshd;
            const [{ ssh }, host, free] = yield* Effect.all([running.client, running.hostFor('bound'), freePort]);
            const bound = yield* ssh.forward(host, yield* decodeForward({ _tag: 'Local', bind: `127.0.0.1:${free}`, connect: sshd }));
            assert.strictEqual(yield* classify(ssh.forward(host, bound)), 'Refused');
        }),
    );

    methods.effect(
        'ends the forward of a killed process, and the connections it carried, with that process',
        Effect.fnUntraced(function* () {
            const [running, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ folder }, host, made] = yield* Effect.all([running.client, running.hostFor('owned'), fs.makeTempDirectoryScoped()]);
            const at = { path: path.join(made, 'bound') };
            const request = yield* Schema.encodeEffect(PeerRequest)({ folder, host, forward: Option.some(yield* decodeForward({ _tag: 'Local', bind: at.path, connect: sshd })), calls: 1, remote: ['true'] });
            const peer = yield* ChildProcess.make(process.execPath, [path.join(import.meta.dirname, 'peer.ts'), request], { stdin: 'ignore', stderr: 'inherit' });
            yield* readLine(peer, 'the forwarding process');
            const open = yield* openProbe(at);
            yield* peer.kill({ killSignal: 'SIGKILL' });
            yield* Effect.timeoutOrElse(open.closed, { duration: '10 seconds', orElse: () => Effect.fail(new Cause.UnknownError(undefined, 'a connection the killed process forwarded stays open')) });
            assert.deepStrictEqual([readBanner(open.first), yield* probe(at)], [Option.some(banner), Option.none()]);
        }),
    );
});
