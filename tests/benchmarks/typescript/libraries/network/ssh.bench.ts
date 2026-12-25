import { Buffer } from 'node:buffer';
import { hash } from 'node:crypto';
import { layer } from '@effect/platform-node/NodeServices';
import { Workload } from '@rasm/bench/workload';
import { SshConnection } from '@rasm/ssh/connection';
import { fakeControlMaster } from '@rasm/testing/ssh/fake-control-master';
import { ByteSize, Effect, FileSystem, Layer } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/ssh', () => {
    it('SFTP transfers over a local control socket', ({ bench, random }) =>
        Effect.gen(function* () {
            const context = yield* Layer.build(layer);
            const run = Effect.runPromiseWith(context);
            const inputs = [4, 64].map((size) => [size, { remote: `/srv/${size}.bin`, upload: `/srv/upload-${size}.bin`, content: random.fork(`file ${size}`).bytes(ByteSize.toNumberUnsafe(ByteSize.mebibytes(size))) }] as const);
            const files = new Map<string, Uint8Array>(inputs.flatMap(([, { remote, upload, content }]) => [[remote, content] as const, [upload, Buffer.alloc(content.length)] as const]));
            const none = new Uint8Array();
            const control = `${yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped()).pipe(Effect.provide(context))}/control`;
            yield* fakeControlMaster(control, {
                sftp: {
                    init: (_, send) => send('version', 3, 'limits@openssh.com', '1'),
                    extended: (request, send) => send('extendedReply', request.readUint32(), 262_144n, 261_120n, 261_120n, 64n),
                    open: (request, send) => send('handle', request.readUint32(), request.readString()),
                    read: (request, send) => {
                        const id = request.readUint32();
                        const file = files.get(request.readString()) ?? none;
                        const offset = Number(request.readUint64());
                        const part = file.subarray(offset, offset + request.readUint32());
                        const [kind, ...fields] = part.length === 0 ? (['status', 1, '', ''] as const) : (['data', part] as const);
                        send(kind, id, ...fields);
                    },
                    write: (request, send) => {
                        const id = request.readUint32();
                        const file = files.get(request.readString()) ?? none;
                        const offset = Number(request.readUint64());
                        file.set(request.readMpInt(), offset);
                        send('status', id, 0, '', '');
                    },
                },
            });
            const sftp = yield* SshConnection.attach(control, { name: 'loopback' }).sftp;
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('sftp.readFile MiB', { work: ({ remote }) => run(sftp.readFile(remote)), verify: (bytes, { content }) => assert.strictEqual(Buffer.compare(bytes, content), 0), digest: (bytes) => hash('sha256', bytes) }),
                    workload('sftp.writeFile MiB', { work: ({ upload, content }) => run(sftp.writeFile(upload, content)), verify: (_, { upload, content }) => assert.strictEqual(Buffer.compare(files.get(upload) ?? none, content), 0) }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise));
});
