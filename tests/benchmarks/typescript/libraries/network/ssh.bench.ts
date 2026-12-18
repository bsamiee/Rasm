import { Buffer } from 'node:buffer';
import { hash } from 'node:crypto';
import { layer } from '@effect/platform-node/NodeServices';
import { Workload } from '@rasm/bench/workload';
import { SshClient } from '@rasm/ssh/client';
import { Destination } from '@rasm/ssh/destination';
import { ByteSize, Effect, FileSystem, identity, Layer, Path, Schema } from 'effect';
import { assert, describe, it } from 'vitest';
import { controlMaster } from '#/control-master';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/ssh', () => {
    it('SFTP transfers over a local control socket', ({ bench, random }) =>
        Effect.gen(function* () {
            const context = yield* Layer.build(layer);
            const run = Effect.runPromiseWith(context);
            const inputs = [4, 64].map((size) => [size, { remote: `/srv/${size}.bin`, upload: `/srv/upload-${size}.bin`, content: random.fork(`file ${size}`).bytes(ByteSize.toNumberUnsafe(ByteSize.mebibytes(size))) }] as const);
            const { sftp, uploaded } = yield* Effect.gen(function* () {
                const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
                const folder = yield* fs.makeTempDirectoryScoped();
                const [ssh, host] = yield* Effect.all([
                    SshClient.make(folder),
                    Schema.decodeEffect(Destination)({
                        name: 'loopback',
                        host: '127.0.0.1',
                        port: 22,
                        user: 'bench',
                        identity: { _tag: 'Agent', socket: '/run/agent.sock' },
                        trust: { _tag: 'HostKeys', keys: ['ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl'] },
                        route: { _tag: 'Direct', preferred: [] },
                        persist: 30_000,
                    }),
                ]);
                yield* ssh.configure(host);
                const read = yield* controlMaster(host.controlPath(path, folder), new Map(inputs.map(([, { remote, content }]) => [remote, content])));
                return { sftp: yield* ssh.sftp(host), uploaded: read };
            }).pipe(Effect.provide(context));
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('sftp.readFile MiB', { work: ({ remote }) => run(sftp.readFile(remote)), verify: (bytes, { content }) => assert.strictEqual(Buffer.compare(bytes, content), 0), digest: (bytes) => hash('sha256', bytes), cost: identity }),
                    workload('sftp.writeFile MiB', { work: ({ upload, content }) => run(sftp.writeFile(upload, content)), verify: (_, { upload, content }) => assert.strictEqual(Buffer.compare(uploaded(upload), content), 0), cost: identity }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise));
});
