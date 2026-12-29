import { once } from 'node:events';
import { connect } from 'node:net';
import { layer } from '@effect/platform-node/NodeServices';
import { it } from '@effect/vitest';
import { runProcess } from '@rasm/process/run';
import { SshClient } from '@rasm/ssh/client';
import type { SshConnection } from '@rasm/ssh/connection';
import type { Destination } from '@rasm/ssh/destination';
import { SshError } from '@rasm/ssh/errors';
import { Cause, Context, Effect, FileSystem, Layer, Queue, Schema, Struct } from 'effect';
import { inject } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

class Sshd extends Context.Service<Sshd>()('@rasm/test-ssh/sshd', {
    make: Effect.gen(function* () {
        const { files, hostKey, signer, name, policy, sshEndpoint, ports } = inject('sshd');
        const fs = yield* FileSystem.FileSystem;
        const exec = (...words: readonly [string, ...string[]]) =>
            Effect.map(
                runProcess(['ssh', '-F', 'none', '-o', 'BatchMode=yes', '-o', 'HostKeyAlgorithms=ssh-ed25519', '-o', 'StrictHostKeyChecking=no', '-o', 'UserKnownHostsFile=/dev/null', '-o', 'LogLevel=ERROR', '-i', files.client, '-p', `${sshEndpoint.dial.port}`, `root@${sshEndpoint.dial.host}`, ...words]),
                ({ stdout }) => stdout.trim(),
            );
        const destination = (alias: string, fields: Partial<typeof Destination.Encoded> = {}): typeof Destination.Encoded => ({ name: alias, user: 'root', ...sshEndpoint.dial, identity: { _tag: 'File', paths: [files.client] }, trust: { _tag: 'HostKeys', keys: [hostKey] }, persist: 30_000, ...fields });
        const reservedPorts = yield* Queue.bounded<(typeof ports)[number]>(ports.length);
        yield* Queue.offerAll(reservedPorts, ports);
        const runForStdout =
            (connection: SshConnection) =>
            (...input: Parameters<typeof connection.run<never, never>>) =>
                Effect.map(connection.run(...input), Struct.get('stdout'));
        return {
            files,
            hostKey,
            signer,
            principal: 'certified',
            name,
            sshEndpoint,
            destination,
            runForStdout,
            reasonOf: (error: unknown) => (Schema.is(SshError)(error) ? error.reason._tag : undefined),
            vacantPort: Effect.acquireDisposable(
                Effect.tryPromise({
                    try: async (signal) => {
                        const socket = connect({ ...sshEndpoint.dial, localAddress: '127.0.0.1' });
                        await once(socket, 'connect', { signal });
                        return socket;
                    },
                    catch: (cause) => new Cause.UnknownError(cause, 'sshd took no connection to hold a loopback port'),
                }),
            ).pipe(Effect.flatMap(({ localPort }) => Effect.fromNullishOr(localPort))),
            port: Effect.acquireRelease(Queue.take(reservedPorts), (endpoint) => Queue.offer(reservedPorts, endpoint)),
            startSshd: (containerPort: number) => Effect.acquireRelease(exec('/usr/sbin/sshd', '-p', `${containerPort}`, ...policy.map((word) => `'${word}'`)), () => Effect.ignore(exec('pkill', '-KILL', '-f', `'^sshd: /usr/sbin/sshd -p ${containerPort} '`))),
            scratch: Effect.acquireRelease(exec('mktemp', '-d'), (remotePath) => Effect.ignore(exec('rm', '-rf', remotePath))),
            client: Effect.fnUntraced(function* (...address: Parameters<typeof destination>) {
                const folder = yield* fs.makeTempDirectoryScoped({ directory: '/tmp' });
                const ssh = yield* SshClient.make(folder);
                const connection = yield* ssh.connect(destination(...address));
                yield* Effect.addFinalizer(() => Effect.ignore(connection.terminate));
                return { ssh, connection, folder, run: runForStdout(connection) };
            }),
        };
    }),
}) {
    static readonly describe = it.layer(Layer.effect(Sshd, Sshd.make).pipe(Layer.provideMerge(layer)), { excludeTestServices: true, concurrent: true });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sshd };
