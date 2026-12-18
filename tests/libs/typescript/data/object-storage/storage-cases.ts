import { assert, it } from '@effect/vitest';
import { assertNone } from '@effect/vitest/utils';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { ByteSize, Effect, type Layer, Predicate, type Scope, Stream } from 'effect';
import { HttpServerRequest, HttpServerResponse } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const StorageCases = {
    suite: <E>(name: string, acquire: Effect.Effect<Layer.Layer<ObjectStorage, E>, never, Scope.Scope>) => {
        it.effect(
            `${name} stores bytes and metadata, heads existing objects, and rejects missing reads`,
            Effect.fnUntraced(function* () {
                yield* Effect.gen(function* () {
                    const storage = yield* ObjectStorage;
                    assertNone(yield* storage.head('missing.txt'));
                    const missing = yield* Effect.flip(storage.get('missing.txt'));
                    assert.strictEqual(missing.reason._tag, 'NotFound');
                    assert.strictEqual(missing.operation, 'get');

                    const created = yield* storage.put('docs/hello.txt', 'hello world', { contentType: 'text/plain' });
                    assert.strictEqual(created.key, 'docs/hello.txt');
                    assert.strictEqual(ByteSize.toNumberUnsafe(created.size), 11);
                    assert.strictEqual(created.contentType, 'text/plain');

                    const headed = yield* storage.head('docs/hello.txt').pipe(Effect.flatMap(Effect.fromOption));
                    assert.strictEqual(headed.key, 'docs/hello.txt');
                    assert.strictEqual(ByteSize.toNumberUnsafe(headed.size), 11);
                    assert.strictEqual(headed.contentType, 'text/plain');
                    assert.strictEqual(headed.etag, created.etag);
                    assert.strictEqual(new TextDecoder().decode(yield* Effect.flatMap(storage.get('docs/hello.txt'), ({ bytes }) => bytes)), 'hello world');
                }).pipe(Effect.provide(yield* acquire));
            }),
        );

        it.effect(
            `${name} honors create-only writes and keeps the original bytes after rejection`,
            Effect.fnUntraced(function* () {
                yield* Effect.gen(function* () {
                    const storage = yield* ObjectStorage;
                    yield* storage.put('object.bin', new Uint8Array([19, 54, 128]), { ifNoneMatch: '*' });
                    const conflict = yield* Effect.flip(storage.put('object.bin', 'replacement', { ifNoneMatch: '*' }));
                    assert.strictEqual(conflict.reason._tag, 'PreconditionFailed');
                    assert.strictEqual(conflict.operation, 'put');
                    assert.deepStrictEqual(yield* Effect.flatMap(storage.get('object.bin'), ({ bytes }) => bytes), new Uint8Array([19, 54, 128]));
                }).pipe(Effect.provide(yield* acquire));
            }),
        );

        it.effect(
            `${name} reads an inclusive range without changing full object size`,
            Effect.fnUntraced(function* () {
                yield* Effect.gen(function* () {
                    const storage = yield* ObjectStorage;
                    yield* storage.put('object.txt', 'hello world');
                    const partial = yield* storage.get('object.txt', { range: { start: 6, end: 10 } });
                    assert.strictEqual(new TextDecoder().decode(yield* partial.bytes), 'world');
                    assert.strictEqual(ByteSize.toNumberUnsafe(partial.info.size), 5);
                    const headed = yield* storage.head('object.txt').pipe(Effect.flatMap(Effect.fromOption));
                    assert.strictEqual(ByteSize.toNumberUnsafe(headed.size), 11);
                }).pipe(Effect.provide(yield* acquire));
            }),
        );

        it.effect(
            `${name} copies bytes without deleting the source and rejects overwrite or absent source`,
            Effect.fnUntraced(function* () {
                yield* Effect.gen(function* () {
                    const storage = yield* ObjectStorage;
                    yield* storage.put('docs/hello.txt', 'hello world');
                    const copied = yield* storage.copy('docs/hello.txt', 'archive/hello.txt', { ifNoneMatch: '*' });
                    assert.strictEqual(copied.key, 'archive/hello.txt');
                    assert.strictEqual(ByteSize.toNumberUnsafe(copied.size), 11);

                    yield* storage.put('docs/hello.txt', 'different');
                    const conflict = yield* Effect.flip(storage.copy('docs/hello.txt', 'archive/hello.txt', { ifNoneMatch: '*' }));
                    assert.strictEqual(conflict.reason._tag, 'PreconditionFailed');
                    assert.strictEqual(conflict.operation, 'copy');
                    const absent = yield* Effect.flip(storage.copy('missing.txt', 'archive/missing.txt'));
                    assert.strictEqual(absent.reason._tag, 'NotFound');
                    assert.strictEqual(absent.operation, 'copy');
                    assertNone(yield* storage.head('archive/missing.txt'));
                    assert.strictEqual(new TextDecoder().decode(yield* Effect.flatMap(storage.get('archive/hello.txt'), ({ bytes }) => bytes)), 'hello world');
                    assert.strictEqual(new TextDecoder().decode(yield* Effect.flatMap(storage.get('docs/hello.txt'), ({ bytes }) => bytes)), 'different');
                }).pipe(Effect.provide(yield* acquire));
            }),
        );

        it.effect(
            `${name} lists ordered objects and delimiter groups, respecting the total limit`,
            Effect.fnUntraced(function* () {
                yield* Effect.gen(function* () {
                    const storage = yield* ObjectStorage;
                    yield* storage.put('docs/sub/nested.txt', 'nested');
                    yield* storage.put('docs/hello.txt', 'top');
                    yield* storage.put('archive/hello.txt', 'archive');
                    const delimited = yield* Stream.runCollect(storage.list({ prefix: 'docs/', delimiter: '/' }));
                    assert.deepStrictEqual(
                        delimited.map((entry) => (Predicate.isString(entry) ? entry : entry.key)),
                        ['docs/hello.txt', 'docs/sub/'],
                    );
                    assert.deepStrictEqual(delimited.filter(Predicate.isString), ['docs/sub/']);
                    const limited = yield* Stream.runCollect(storage.list({ limit: 1 }));
                    assert.deepStrictEqual(
                        limited.map((entry) => (Predicate.isString(entry) ? entry : entry.key)),
                        ['archive/hello.txt'],
                    );
                }).pipe(Effect.provide(yield* acquire));
            }),
        );

        it.effect(
            `${name} serves complete HTTP representations and byte ranges`,
            Effect.fnUntraced(function* () {
                yield* Effect.gen(function* () {
                    const storage = yield* ObjectStorage;
                    yield* storage.put('docs/hello.txt', 'hello world', { contentType: 'text/plain' });
                    const full = yield* storage.serve({ key: 'docs/hello.txt' }).pipe(Effect.provideService(HttpServerRequest.HttpServerRequest, HttpServerRequest.fromWeb(new Request('https://storage.test/docs/hello.txt'))));
                    const fullResponse = HttpServerResponse.toWeb(full);
                    assert.strictEqual(fullResponse.status, 200);
                    assert.strictEqual(fullResponse.headers.get('content-length'), '11');
                    assert.strictEqual(yield* Effect.promise(() => fullResponse.text()), 'hello world');

                    const range = yield* storage.serve({ key: 'docs/hello.txt' }).pipe(Effect.provideService(HttpServerRequest.HttpServerRequest, HttpServerRequest.fromWeb(new Request('https://storage.test/docs/hello.txt', { headers: { range: 'bytes=0-4' } }))));
                    const rangeResponse = HttpServerResponse.toWeb(range);
                    assert.strictEqual(rangeResponse.status, 206);
                    assert.strictEqual(rangeResponse.headers.get('content-range'), 'bytes 0-4/11');
                    assert.strictEqual(rangeResponse.headers.get('content-length'), '5');
                    assert.strictEqual(yield* Effect.promise(() => rangeResponse.text()), 'hello');
                }).pipe(Effect.provide(yield* acquire));
            }),
        );

        it.effect(
            `${name} deletes single and grouped objects idempotently without affecting unselected keys`,
            Effect.fnUntraced(function* () {
                yield* Effect.gen(function* () {
                    const storage = yield* ObjectStorage;
                    yield* Effect.forEach(['a.txt', 'b.txt', 'c.txt', 'kept.txt'], (key) => storage.put(key, key), { discard: true });
                    yield* storage.deleteMany(['a.txt', 'b.txt', 'never-existed.txt']);
                    yield* storage.delete('c.txt');
                    yield* storage.delete('c.txt');
                    assertNone(yield* storage.head('a.txt'));
                    assertNone(yield* storage.head('b.txt'));
                    assertNone(yield* storage.head('c.txt'));
                    assert.strictEqual(new TextDecoder().decode(yield* Effect.flatMap(storage.get('kept.txt'), ({ bytes }) => bytes)), 'kept.txt');
                }).pipe(Effect.provide(yield* acquire));
            }),
        );
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { StorageCases };
