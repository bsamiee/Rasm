import { Buffer } from 'node:buffer';
import { hash } from 'node:crypto';
import { layer } from '@effect/platform-node/NodeServices';
import { SshClient } from '@rasm/ssh/client';
import { Destination } from '@rasm/ssh/destination';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Effect, FileSystem, Layer, Path, Schema } from 'effect';
import { assert, describe, it } from 'vitest';
import { ControlMaster } from '#/control-master';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(64 * 1024, 64 * 1024 * 1024);
const DESTINATION = {
    name: 'loopback',
    host: '127.0.0.1',
    port: 22,
    user: 'bench',
    identity: { _tag: 'Agent', socket: '/run/agent.sock' },
    trust: { _tag: 'HostKeys', keys: ['ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl'] },
    route: { _tag: 'Direct', preferred: [] },
    persist: 30_000,
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/ssh', () => {
    it('SFTP file transfer over a loopback multiplexer', ({ bench, random }) =>
        Effect.gen(function* () {
            const context = yield* Layer.build(layer);
            const run = Effect.runPromiseWith(context);
            const files = Array.map(SIZES, (size) => ({ size, path: `/srv/${size}.bin`, upload: `/srv/upload-${size}.bin`, source: random.fork(`file-${size}`).bytes(size) }));
            const { sftp, master } = yield* Effect.gen(function* () {
                const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
                const folder = yield* fs.makeTempDirectoryScoped();
                const [ssh, host] = yield* Effect.all([SshClient.make(folder), Schema.decodeEffect(Destination)(DESTINATION)]);
                yield* ssh.configure(host);
                const served = yield* ControlMaster.serve(host.controlPath(path, folder), new Map(files.map(({ path: remote, source }) => [remote, source])));
                return { sftp: yield* ssh.sftp(host), master: served };
            }).pipe(Effect.provide(context));
            const rows = Array.map(files, ({ size, path, upload, source }) => [
                BenchmarkCase.async(bench, `sftp.readFile ${size / 1024} KiB`, {
                    work: () => run(sftp.readFile(path)),
                    validate: (read) => assert.strictEqual(Buffer.compare(read, source), 0),
                    fingerprint: (read) => hash('sha256', read),
                }),
                BenchmarkCase.async(bench, `sftp.writeFile ${size / 1024} KiB`, {
                    work: () => run(sftp.writeFile(upload, source).pipe(Effect.as(upload))),
                    validate: (written) => assert.strictEqual(Buffer.compare(master.uploaded(written), source), 0),
                }),
            ]);
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.runPromise));
});
