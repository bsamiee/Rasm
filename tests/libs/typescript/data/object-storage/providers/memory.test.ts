import { assert, it, layer } from '@effect/vitest';
import { PresignedUrl } from '@rasm/object-storage/presigned-url';
import { MemoryProvider } from '@rasm/object-storage/providers/memory';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Array, Effect, ErrorReporter, Formatter, Layer, Record, Result, Schema, Stream, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { Headers, HttpServerRequest } from 'effect/http';
import { TestClock, TestConsole } from 'effect/testing';
import { storageCases } from '#/storage-cases';

// --- [TYPES] ---------------------------------------------------------------------------

const Key = Schema.NonEmptyArray(Schema.Literals(['a', 'b', '/'])).check(Schema.isMaxLength(6));

// --- [OPERATIONS] ----------------------------------------------------------------------

const nameOf = ObjectStorage.Entry.match({ Folder: Struct.get('prefix'), Object: ({ info }) => info.key });

const observe = (prefix: string) =>
    ObjectStorage.use((storage) =>
        Stream.runCollect(storage.list({ prefix })).pipe(
            Effect.flatMap(
                Effect.forEach(({ key, etag }) =>
                    storage.get(key).pipe(
                        Effect.flatMap(({ bytes }) => bytes),
                        Effect.map((body) => [key, { body, etag }] as const),
                    ),
                ),
            ),
            Effect.map(Record.fromEntries),
            Effect.orDie,
        ),
    );

// --- [FIXTURES] ------------------------------------------------------------------------

const memoryWith = (initial: Record.ReadonlyRecord<string, string>) => MemoryProvider.layer({ objects: initial }).pipe(Layer.provide(Digest.layerWebCrypto));

// --- [TESTS] ---------------------------------------------------------------------------

layer(memoryWith({}))('MemoryProvider', (suite) => {
    storageCases(suite, { invalidKeys: [''], apart: ['x/../a', 'x/./a'], runs: 100, observe });

    suite.effect.each([
        { operation: 'endpoint', attempt: ObjectStorage.use((storage) => storage.endpoint), attributes: {} },
        { operation: 'abortUpload', attempt: ObjectStorage.use((storage) => storage.abortUpload('k', 'upload')), attributes: { key: 'k' } },
        { operation: 'sign', attempt: ObjectStorage.use((storage) => storage.sign(PresignedUrl.Request.cases.GetObject.make({ key: 'k' }))), attributes: { key: 'k' } },
    ] as const)(
        'refuses $operation as unsupported, reporting the key where it has one',
        Effect.fnUntraced(function* ({ operation, attempt, attributes }) {
            const error = yield* Effect.flip(attempt);
            assert.deepStrictEqual(error[ErrorReporter.attributes], { subject: operation, reason: 'Unsupported', ...attributes });
        }),
    );
});

it.effect.each([
    { reason: { _tag: 'NotFound' }, status: 404, wait: undefined, logged: /^\[\]$/v },
    { reason: { _tag: 'InvalidKey' }, status: 404, wait: undefined, logged: /^\[\]$/v },
    { reason: { _tag: 'AccessDenied' }, status: 502, wait: undefined, logged: /get: access denied \(k\)/v },
    { reason: { _tag: 'Throttled', retryAfter: Result.getSuccess(Headers.parseRetryAfter('Thu, 01 Jan 1970 00:00:01 GMT')) }, status: 503, wait: '1', logged: /get: throttled/v },
] as const)(
    'answers $status when a provider reports $reason._tag, with the wait it asks for, logging a failure and no expected answer',
    Effect.fnUntraced(function* ({ reason, status, wait, logged }) {
        yield* TestClock.adjust('600 millis');
        const failure = Effect.fail(reason);
        const refusing = ObjectStorage.driver(() => Effect.succeed({ head: () => failure, get: () => failure, put: () => failure, list: { keys: () => failure }, delete: { limit: 1, run: () => failure } }));
        const response = yield* ObjectStorage.use((storage) => storage.serve({ key: 'k' })).pipe(Effect.provide(refusing.layer(undefined)), Effect.provideService(HttpServerRequest.HttpServerRequest, HttpServerRequest.fromWeb(new Request('https://storage.test/k'))));
        assert.deepStrictEqual([response.status, response.headers['retry-after']], [status, wait]);
        assert.match(Formatter.format(yield* TestConsole.logLines), logged);
    }),
);

it.effect(
    'takes the ETag * for any object there is',
    Effect.fnUntraced(
        function* () {
            const storage = yield* ObjectStorage;
            yield* storage.put('held', 'second', { ifMatch: '*' });
            const error = yield* Effect.flip(storage.put('absent', 'first', { ifMatch: '*' }));
            assert.strictEqual(error.reason._tag, 'PreconditionFailed');
        },
        Effect.provide(memoryWith({ held: 'first' })),
    ),
);

it.effect.prop(
    'lists ascending entries, each key under the prefix in exactly one of them, and each group cut after its first delimiter',
    { keys: Schema.Array(Key).check(Schema.isMaxLength(12)), prefix: Schema.Array(Schema.Literals(['a', 'b', '/'])).check(Schema.isMaxLength(2)) },
    Effect.fnUntraced(function* ({ keys, prefix: characters }) {
        const prefix = characters.join('');
        const storedKeys = Array.dedupe(keys.map((key) => key.join('')));
        const entries = yield* ObjectStorage.use((storage) => Stream.runCollect(storage.listFolder({ prefix }))).pipe(Effect.provide(memoryWith(Record.fromIterableWith(storedKeys, (key) => [key, key]))));
        const covering = entries.map(ObjectStorage.Entry.match({ Folder: (entry) => storedKeys.filter((key) => key.startsWith(entry.prefix)), Object: ({ info }) => storedKeys.filter((key) => key === info.key) }));
        const names = entries.map(nameOf);
        assert.deepStrictEqual(names, Array.dedupe(names).toSorted());
        assert.sameMembers(
            covering.flat(),
            storedKeys.filter((key) => key.startsWith(prefix)),
        );
        assert.deepStrictEqual(
            names.map((name) => name.indexOf('/', prefix.length)),
            entries.map((entry) => (entry._tag === 'Folder' ? entry.prefix.length - 1 : -1)),
        );
    }),
);
