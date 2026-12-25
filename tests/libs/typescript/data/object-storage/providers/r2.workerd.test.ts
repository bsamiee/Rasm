import type { InferEnv, UnwrapConfig } from '@cloudflare/config/public';
import { assert, expect, layer } from '@effect/vitest';
import { R2 } from '@rasm/object-storage/providers/r2.workerd';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { env } from 'cloudflare:workers';
import { Effect, Record, Stream } from 'effect';
import type config from '#/cloudflare.config';
import { storageCases } from '#/storage-cases';

// --- [VALUES] --------------------------------------------------------------------------

const { BUCKET } = env;

// --- [TYPES] ---------------------------------------------------------------------------

declare global {
    namespace Cloudflare {
        interface Env {
            readonly BUCKET: InferEnv<UnwrapConfig<UnwrapConfig<typeof config>['worker']>>['BUCKET'];
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const observe = Effect.fnUntraced(function* (prefix: string) {
    const { objects } = yield* Effect.promise(() => BUCKET.list({ prefix }));
    const entries = yield* Effect.forEach(objects, ({ key, httpEtag }) =>
        Effect.promise(async () => {
            const object = await BUCKET.get(key);
            const body = await object?.arrayBuffer();
            return [key, { body: new Uint8Array(body ?? new ArrayBuffer()), etag: httpEtag }] as const;
        }),
    );
    return Record.fromEntries(entries);
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(R2.layer({ bucket: BUCKET }), { excludeTestServices: true })('R2', (it) => {
    storageCases(it, { deleteLimit: 1000, invalidKeys: [''], apart: ['x/../a', 'x/./a'], observe });

    it.effect.each([0, 5 * 1024 * 1024])(
        'stores a stream of unstated size ending on a multipart part boundary, at %i bytes',
        Effect.fnUntraced(function* (size) {
            const storage = yield* ObjectStorage;
            const expected = new Uint8Array(size).fill(42);
            yield* storage.put('boundary', Stream.make(expected));
            const object = yield* Effect.promise(() => BUCKET.get('boundary')).pipe(Effect.flatMap(Effect.fromNullishOr));
            const stored = yield* Effect.promise(() => object.arrayBuffer());
            assert.deepStrictEqual([object.size, stored.byteLength, new Uint8Array(stored).findIndex((byte) => byte !== 42)], [size, size, -1]);
        }),
    );

    it.effect.each([
        { name: 'create-only', condition: { ifNoneMatch: '*' } },
        { name: 'replace-only', condition: { ifMatch: '*' } },
    ] as const)(
        'refuses a $name stream of unstated size, whose condition an R2 multipart upload cannot check',
        Effect.fnUntraced(function* ({ condition }) {
            const storage = yield* ObjectStorage;
            yield* storage.put('conditional', 'held');
            const error = yield* Effect.flip(storage.put('conditional', Stream.make(new TextEncoder().encode('replacement')), condition));
            assert.strictEqual(error.reason._tag, 'Unsupported');
            const stored = yield* Effect.flatMap(storage.get('conditional'), ({ bytes }) => bytes);
            assert.strictEqual(new TextDecoder().decode(stored), 'held');
        }),
    );

    it.effect(
        'drops an open multipart upload, after which it cannot complete and dropping it again succeeds',
        Effect.fnUntraced(function* () {
            const upload = yield* Effect.promise(() => BUCKET.createMultipartUpload('abandoned'));
            const part = yield* Effect.promise(() => upload.uploadPart(1, 'part'));
            yield* ObjectStorage.use((storage) => storage.abortUpload('abandoned', upload.uploadId));
            yield* Effect.promise(() => expect(upload.complete([part])).rejects.toThrow('The specified multipart upload does not exist.'));
            yield* ObjectStorage.use((storage) => storage.abortUpload('abandoned', upload.uploadId));
        }),
    );
});
