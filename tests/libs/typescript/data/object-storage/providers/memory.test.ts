import { assert, it } from '@effect/vitest';
import { Presigned } from '@rasm/object-storage/presigned';
import { Memory } from '@rasm/object-storage/providers/memory';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Effect, Layer } from 'effect';
import { Digest } from 'effect/crypto';
import { StorageCases } from '#/storage-cases';

// --- [COMPOSITION] ---------------------------------------------------------------------

StorageCases.suite('memory', Effect.succeed(Memory.layer().pipe(Layer.provide(Digest.layerWebCrypto))));

it.effect(
    'reports unsupported endpoint, sign, and abort operations',
    Effect.fnUntraced(function* () {
        yield* Effect.gen(function* () {
            const storage = yield* ObjectStorage;
            const endpoint = yield* Effect.flip(storage.endpoint);
            const abort = yield* Effect.flip(storage.abortUpload('k', 'up'));
            const sign = yield* Effect.flip(storage.sign(Presigned.Request.cases.GetObject.make({ key: 'k' })));
            assert.strictEqual(endpoint.reason._tag, 'Unsupported');
            assert.strictEqual(endpoint.operation, 'endpoint');
            assert.strictEqual(abort.reason._tag, 'Unsupported');
            assert.strictEqual(abort.operation, 'abort');
            assert.strictEqual(sign.reason._tag, 'Unsupported');
            assert.strictEqual(sign.operation, 'sign');
        }).pipe(Effect.provide(Memory.layer().pipe(Layer.provide(Digest.layerWebCrypto))));
    }),
);
