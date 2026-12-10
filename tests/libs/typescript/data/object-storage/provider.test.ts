import { assert, it } from '@effect/vitest';
import { Presigned } from '@rasm/object-storage/presigned';
import { Memory } from '@rasm/object-storage/providers/memory';
import { S3 } from '@rasm/object-storage/providers/s3';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Array, ByteSize, Duration, Effect, Layer, Option, Predicate, Record, Redacted, Schema, Stream } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIGNING_LAYER = S3.layer({
    bucket: 'provider-test',
    endpoint: 'https://s3.example.test',
    publicEndpoint: Option.none(),
    region: 'us-east-1',
    accessKeyId: Redacted.make('AKIAEXAMPLE'),
    secretAccessKey: Redacted.make('secret-example'),
    sessionToken: Option.none(),
});

const MEMORY_ENV = Memory.layer().pipe(Layer.provide(Digest.layerWebCrypto));

const EXPIRY_CASES = [
    { label: 'default 15 minutes', expiresIn: undefined, expected: '900' },
    { label: 'zero clamps to 1 second', expiresIn: Duration.zero, expected: '1' },
    { label: 'sub-second clamps to 1 second', expiresIn: Duration.millis(250), expected: '1' },
    { label: 'maximum 7 days', expiresIn: Duration.days(7), expected: '604800' },
] as const;

const INVALID_EXPIRY_CASES = [
    { label: '7 days + 1 second', expiresIn: Duration.seconds(7 * 86_400 + 1) },
    { label: 'infinite duration', expiresIn: Duration.infinity },
] as const;

const SEGMENT = Schema.String.check(Schema.isPattern(/^[a-z0-9]{1,5}$/u));
const KEY_SCHEMA = Schema.NonEmptyArray(SEGMENT).pipe(Schema.check(Schema.isMaxLength(4)));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each(EXPIRY_CASES)(
    'signExpiry accepts $label ($expected s)',
    Effect.fnUntraced(function* ({ expiresIn, expected }) {
        const signed = yield* ObjectStorage.use((storage) => storage.sign(Presigned.Request.cases.GetObject.make({ key: 'a.bin' }), { expiresIn })).pipe(Effect.provide(SIGNING_LAYER));
        assert.strictEqual(new URL(signed.url).searchParams.get('X-Amz-Expires'), expected);
    }),
);

it.effect.each(INVALID_EXPIRY_CASES)(
    'signExpiry refuses $label with ExpiryOutOfRange',
    Effect.fnUntraced(function* ({ expiresIn }) {
        const failure = yield* ObjectStorage.use((storage) => storage.sign(Presigned.Request.cases.GetObject.make({ key: 'a.bin' }), { expiresIn })).pipe(
            Effect.provide(SIGNING_LAYER),
            Effect.flip,
        );
        assert.strictEqual(failure.reason._tag, 'ExpiryOutOfRange');
        assert.strictEqual(failure.operation, 'sign');
    }),
);

it.effect(
    'preconditionFails enforces ifNoneMatch and ifMatch across absent and present objects',
    Effect.fnUntraced(function* () {
        yield* Effect.gen(function* () {
            const storage = yield* ObjectStorage;

            const missingIfMatch = yield* Effect.flip(storage.put('k', 'v1', { ifMatch: '*' }));
            assert.strictEqual(missingIfMatch.reason._tag, 'PreconditionFailed');

            const created = yield* storage.put('k', 'v1', { ifNoneMatch: '*' });
            assert.isDefined(created.etag);

            const duplicate = yield* Effect.flip(storage.put('k', 'v2', { ifNoneMatch: '*' }));
            assert.strictEqual(duplicate.reason._tag, 'PreconditionFailed');

            const wrongTag = yield* Effect.flip(storage.put('k', 'v2', { ifMatch: '"wrong"' }));
            assert.strictEqual(wrongTag.reason._tag, 'PreconditionFailed');

            const matched = yield* storage.put('k', 'v2', { ifMatch: created.etag });
            assert.notStrictEqual(matched.etag, created.etag);

            const wildcard = yield* storage.put('k', 'v3', { ifMatch: '*' });
            assert.strictEqual(ByteSize.toNumberUnsafe(wildcard.size), 2);
        }).pipe(Effect.provide(MEMORY_ENV));
    }),
);

it.effect(
    'resolveRead clamps range end, enforces ifMatch, and rejects invalid or out-of-bounds ranges',
    Effect.fnUntraced(function* () {
        yield* Effect.gen(function* () {
            const storage = yield* ObjectStorage;
            const stored = yield* storage.put('alphabet', 'abcdefghij');
            yield* storage.put('empty', '');

            const closed = yield* storage.get('alphabet', { range: { start: 2, end: 5 } });
            assert.strictEqual(new TextDecoder().decode(yield* closed.bytes), 'cdef');
            assert.strictEqual(ByteSize.toNumberUnsafe(closed.info.size), 4);

            const clamped = yield* storage.get('alphabet', { range: { start: 7, end: 999 } });
            assert.strictEqual(new TextDecoder().decode(yield* clamped.bytes), 'hij');
            assert.strictEqual(ByteSize.toNumberUnsafe(clamped.info.size), 3);

            const openEnded = yield* storage.get('alphabet', { range: { start: 8 } });
            assert.strictEqual(new TextDecoder().decode(yield* openEnded.bytes), 'ij');
            assert.strictEqual(ByteSize.toNumberUnsafe(openEnded.info.size), 2);

            const atEnd = yield* Effect.flip(storage.get('alphabet', { range: { start: 10 } }));
            assert.strictEqual(atEnd.reason._tag, 'RangeNotSatisfiable');

            const reversed = yield* Effect.flip(storage.get('alphabet', { range: { start: 5, end: 3 } }));
            assert.strictEqual(reversed.reason._tag, 'RangeNotSatisfiable');

            const emptyRange = yield* Effect.flip(storage.get('empty', { range: { start: 0 } }));
            assert.strictEqual(emptyRange.reason._tag, 'RangeNotSatisfiable');

            const badMatch = yield* Effect.flip(storage.get('alphabet', { ifMatch: '"mismatch"' }));
            assert.strictEqual(badMatch.reason._tag, 'PreconditionFailed');

            const goodMatch = yield* storage.get('alphabet', { ifMatch: stored.etag });
            assert.strictEqual(new TextDecoder().decode(yield* goodMatch.bytes), 'abcdefghij');
        }).pipe(Effect.provide(MEMORY_ENV));
    }),
);

it.effect.prop(
    'groupEntries sorts ascending, deduplicates delimiter prefixes, and partitions every matching key',
    {
        paths: Schema.Array(KEY_SCHEMA).check(Schema.isMaxLength(20)),
        prefixIndex: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 5 })),
    },
    Effect.fnUntraced(function* ({ paths, prefixIndex }) {
        const keys = Array.dedupe(paths.map((segments) => segments.join('/')));
        const prefix = Option.match(Array.get(keys, prefixIndex), {
            onNone: () => '',
            onSome: (key) => `${key.split('/')[0] ?? ''}/`,
        });
        const storageLayer = Memory.layer(Record.fromEntries(keys.map((key) => [key, key] as const))).pipe(Layer.provide(Digest.layerWebCrypto));
        const listed = yield* ObjectStorage.use((storage) => Stream.runCollect(storage.list({ prefix, delimiter: '/' }))).pipe(Effect.provide(storageLayer));

        const labels = listed.map((entry) => (Predicate.isString(entry) ? entry : entry.key));
        assert.deepStrictEqual(labels, [...labels].toSorted());
        assert.strictEqual(new Set(labels).size, labels.length);

        const prefixes = new Set(listed.filter(Predicate.isString));
        const files = new Set(listed.flatMap((entry) => (Predicate.isString(entry) ? [] : [entry.key])));
        const matching = keys.filter((key) => key.startsWith(prefix));

        matching.forEach((key) => {
            const slash = key.indexOf('/', prefix.length);
            assert.isTrue(slash === -1 ? files.has(key) : prefixes.has(key.slice(0, slash + 1)));
        });
    }),
    { arbitrary: { runs: 60, seed: 42 } },
);
