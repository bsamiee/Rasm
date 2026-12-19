import { assert, it } from '@effect/vitest';
import { Memory } from '@rasm/object-storage/providers/memory';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Array, Effect, Layer, Predicate, Record, Schema, Stream } from 'effect';
import { Digest } from 'effect/crypto';

// --- [MODELS] --------------------------------------------------------------------------

const Key = Schema.NonEmptyArray(Schema.Literals(['a', 'b', '/'])).check(Schema.isMaxLength(6));

// --- [OPERATIONS] ----------------------------------------------------------------------

const holding = (initial: Record.ReadonlyRecord<string, string>) => Memory.layer(initial).pipe(Layer.provide(Digest.layerWebCrypto));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'refuses the first byte of an empty object while allowing an unrestricted read',
    Effect.fnUntraced(
        function* () {
            const { get } = yield* ObjectStorage;
            const failure = yield* Effect.flip(get('k', { range: { start: 0 } }));
            const { bytes } = yield* get('k');
            assert.deepStrictEqual([failure.reason._tag, yield* bytes], ['RangeNotSatisfiable', new Uint8Array()]);
        },
        Effect.provide(holding({ k: '' })),
    ),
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
        const entries = yield* ObjectStorage.use((storage) => Stream.runCollect(storage.list({ prefix, delimiter: '/' }))).pipe(Effect.provide(holding(Record.fromIterableWith(held, (key) => [key, key]))));
        const covering = entries.map((entry) => (Predicate.isString(entry) ? held.filter((key) => key.startsWith(entry)) : held.filter((key) => key === entry.key)));
        const names = entries.map((entry) => (Predicate.isString(entry) ? entry : entry.key));
        assert.deepStrictEqual(names, Array.dedupe(names).toSorted());
        assert.sameMembers(
            covering.flat(),
            held.filter((key) => key.startsWith(prefix)),
        );
        assert.deepStrictEqual(
            names.map((name) => name.indexOf('/', prefix.length)),
            entries.map((entry) => (Predicate.isString(entry) ? entry.length - 1 : -1)),
        );
    }),
);
