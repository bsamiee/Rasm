import { Buffer } from 'node:buffer';
import { hash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { Workload } from '@rasm/bench/workload';
import { Directory } from '@rasm/object-storage/providers/directory';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Array, ByteSize, Effect, FileSystem, identity, Layer, Order, Stream } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/object-storage', () => {
    it('directory object writes and reads', ({ bench, random }) =>
        Effect.gen(function* () {
            const root = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const run = Effect.runPromiseWith(yield* Layer.build(Directory.layer({ root })));
            const inputs = [4, 64].map((size) => [size, { key: `renders/${size}.exr`, body: random.fork(`body ${size}`).bytes(ByteSize.toNumberUnsafe(ByteSize.mebibytes(size))) }] as const);
            yield* Effect.promise(() => run(ObjectStorage.use((storage) => Effect.forEach(inputs, ([, { key, body }]) => storage.put(key, body), { discard: true }))));
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('storage.put MiB', {
                        work: ({ key, body }) => run(ObjectStorage.use((storage) => storage.put(key, body))),
                        verify: ({ size }, { key, body }) => {
                            assert.strictEqual(ByteSize.toNumberUnsafe(size), body.length);
                            assert.strictEqual(Buffer.compare(readFileSync(join(root, key)), body), 0);
                        },
                        digest: ({ key, size }) => [key, size],
                        cost: identity,
                    }),
                    workload('storage.get MiB', { work: ({ key }) => run(ObjectStorage.use((storage) => Effect.flatMap(storage.get(key), ({ bytes }) => bytes))), verify: (bytes, { body }) => assert.strictEqual(Buffer.compare(bytes, body), 0), digest: (bytes) => hash('sha256', bytes), cost: identity }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));

    it('directory listing under a prefix', ({ bench }) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const inputs = yield* Effect.forEach([100, 1000], (count) =>
                Effect.gen(function* () {
                    const root = yield* fs.makeTempDirectoryScoped();
                    const run = Effect.runPromiseWith(yield* Layer.build(Directory.layer({ root })));
                    const keys = Array.makeBy(count, (index) => `sheets/level-${index % 10}/${index}.svg`);
                    yield* Effect.promise(() => run(ObjectStorage.use((storage) => Effect.forEach(keys, (key, index) => storage.put(key, 'x'.repeat(index + 1)), { discard: true }))));
                    return [
                        count,
                        {
                            run,
                            expected: Array.sortWith(
                                keys.map((key, index) => [key, index + 1] as const),
                                ([key]) => key,
                                Order.String,
                            ),
                        },
                    ] as const;
                }),
            );
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('storage.list objects', {
                        work: ({ run }) => run(ObjectStorage.use((storage) => Stream.runCollect(storage.list({ prefix: 'sheets/' })))),
                        verify: (listed, { expected }) =>
                            assert.deepStrictEqual(
                                listed.map((entry) => (typeof entry === 'string' ? entry : ([entry.key, ByteSize.toNumberUnsafe(entry.size)] as const))),
                                expected,
                            ),
                        digest: (listed) => listed.map((entry) => (typeof entry === 'string' ? entry : entry.key)),
                        cost: identity,
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));
});
