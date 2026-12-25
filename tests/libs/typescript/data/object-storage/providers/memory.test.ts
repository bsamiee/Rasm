import { assert, it, layer } from '@effect/vitest';
import { PresignedUrl } from '@rasm/object-storage/presigned-url';
import { MemoryProvider } from '@rasm/object-storage/providers/memory';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Array, Effect, ErrorReporter, Formatter, Layer, Record, Schema, Stream, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { HttpServerRequest } from 'effect/http';
import { TestConsole } from 'effect/testing';
import { storageCases } from '#/storage-cases';

// --- [TYPES] ---------------------------------------------------------------------------

const Key = Schema.NonEmptyArray(Schema.Literals(['a', 'b', '/'])).check(Schema.isMaxLength(6));

// --- [OPERATIONS] ----------------------------------------------------------------------

const nameOf = ObjectStorage.Entry.match({ Folder: Struct.get('prefix'), Object: ({ info }) => info.key });

// --- [FIXTURES] ------------------------------------------------------------------------

const holding = (initial: Record.ReadonlyRecord<string, string>) => MemoryProvider.layer({ objects: initial }).pipe(Layer.provide(Digest.layerWebCrypto));

// --- [TESTS] ---------------------------------------------------------------------------

layer(holding({}))('MemoryProvider', (suite) => {
    storageCases(suite);

    suite.effect.each([
        { operation: 'endpoint', attempt: ObjectStorage.use((storage) => storage.endpoint), held: {} },
        { operation: 'abort', attempt: ObjectStorage.use((storage) => storage.abortUpload('k', 'upload')), held: { key: 'k' } },
        { operation: 'sign', attempt: ObjectStorage.use((storage) => storage.sign(PresignedUrl.Request.cases.GetObject.make({ key: 'k' }))), held: { key: 'k' } },
    ] as const)(
        'refuses $operation as unsupported, reporting the key where it has one',
        Effect.fnUntraced(function* ({ operation, attempt, held }) {
            const error = yield* Effect.flip(attempt);
            assert.deepStrictEqual(error[ErrorReporter.attributes], { subject: operation, reason: 'Unsupported', ...held });
        }),
    );
});

it.effect.each([
    { reason: 'NotFound', status: 404, logged: /^\[\]$/v },
    { reason: 'AccessDenied', status: 502, logged: /get: access denied \(k\)/v },
] as const)(
    'answers $status when a provider reports $reason, logging a failure and no expected answer',
    Effect.fnUntraced(function* ({ reason, status, logged }) {
        const refused = Effect.fail({ _tag: reason });
        const refusing = ObjectStorage.driver(() => Effect.succeed({ head: () => refused, get: () => refused, put: () => refused, list: { keys: () => refused }, delete: { limit: 1, run: () => refused } }));
        const response = yield* ObjectStorage.use((storage) => storage.serve({ key: 'k' })).pipe(Effect.provide(refusing.layer(undefined)), Effect.provideService(HttpServerRequest.HttpServerRequest, HttpServerRequest.fromWeb(new Request('https://storage.test/k'))));
        assert.strictEqual(response.status, status);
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
        Effect.provide(holding({ held: 'first' })),
    ),
);

it.effect.prop(
    'lists ascending entries, each key under the prefix in exactly one of them, and each group cut after its first delimiter',
    { keys: Schema.Array(Key).check(Schema.isMaxLength(12)), prefix: Schema.Array(Schema.Literals(['a', 'b', '/'])).check(Schema.isMaxLength(2)) },
    Effect.fnUntraced(function* ({ keys, prefix: characters }) {
        const prefix = characters.join('');
        const held = Array.dedupe(keys.map((key) => key.join('')));
        const entries = yield* ObjectStorage.use((storage) => Stream.runCollect(storage.folder({ prefix }))).pipe(Effect.provide(holding(Record.fromIterableWith(held, (key) => [key, key]))));
        const covering = entries.map(ObjectStorage.Entry.match({ Folder: (entry) => held.filter((key) => key.startsWith(entry.prefix)), Object: ({ info }) => held.filter((key) => key === info.key) }));
        const names = entries.map(nameOf);
        assert.deepStrictEqual(names, Array.dedupe(names).toSorted());
        assert.sameMembers(
            covering.flat(),
            held.filter((key) => key.startsWith(prefix)),
        );
        assert.deepStrictEqual(
            names.map((name) => name.indexOf('/', prefix.length)),
            entries.map((entry) => (entry._tag === 'Folder' ? entry.prefix.length - 1 : -1)),
        );
    }),
);
