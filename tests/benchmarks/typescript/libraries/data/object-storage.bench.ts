import { Buffer } from 'node:buffer';
import { hash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { Workload } from '@rasm/bench/workload';
import { Directory } from '@rasm/object-storage/providers/directory';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Array, ByteSize, Effect, FileSystem, Layer, Order, Stream } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/object-storage', () => {
    it('directory object writes and reads', ({ bench, random }) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const root = yield* fs.makeTempDirectoryScoped();
            const context = yield* Layer.build(Directory.layer({ root }));
            const run = Effect.runPromiseWith(context);
            const inputs = [4, 64].map((size) => [size, { key: `renders/${size}.exr`, readKey: `source/${size}.exr`, body: random.fork(`body ${size}`).bytes(ByteSize.toNumberUnsafe(ByteSize.mebibytes(size))) }] as const);
            yield* ObjectStorage.use((storage) => Effect.forEach(inputs, ([, { readKey, body }]) => storage.put(readKey, body), { discard: true })).pipe(Effect.provideContext(context));
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('storage.put MiB', {
                        work: ({ key, body }) => run(ObjectStorage.use((storage) => storage.put(key, body))),
                        verify: ({ key: stored, size }, { key, body }) => {
                            assert.deepStrictEqual([stored, ByteSize.toNumberUnsafe(size)], [key, body.length]);
                            assert.strictEqual(Buffer.compare(readFileSync(join(root, key)), body), 0);
                        },
                        digest: ({ key, size }) => [key, size],
                    }),
                    workload('storage.get MiB', { work: ({ readKey }) => run(ObjectStorage.use((storage) => Effect.flatMap(storage.get(readKey), ({ bytes }) => bytes))), verify: (bytes, { body }) => assert.strictEqual(Buffer.compare(bytes, body), 0), digest: (bytes) => hash('sha256', bytes) }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));

    it('directory listing under a prefix', ({ bench }) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const inputs = yield* Effect.forEach([100, 1000], (count) =>
                Effect.gen(function* () {
                    const root = yield* fs.makeTempDirectoryScoped();
                    const context = yield* Layer.build(Directory.layer({ root }));
                    const expected = Array.makeBy(count, (index) => [`sheets/level-${index % 10}/${index}.svg`, index + 1] as const);
                    yield* ObjectStorage.use((storage) => Effect.forEach([...expected, ['sheets-archive/level-0/0.svg', 17] as const], ([key, size]) => storage.put(key, 'x'.repeat(size)), { discard: true })).pipe(Effect.provideContext(context));
                    return [count, { run: Effect.runPromiseWith(context), expected: Array.sortWith(expected, ([key]) => key, Order.String) }] as const;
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
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));
});
