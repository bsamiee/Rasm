import { assert, layer } from '@effect/vitest';
import { Presigned } from '@rasm/object-storage/presigned';
import { Memory } from '@rasm/object-storage/providers/memory';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Effect, ErrorReporter, Layer } from 'effect';
import { Digest } from 'effect/crypto';
import { storageCases } from '#/storage-cases';

// --- [TESTS] ---------------------------------------------------------------------------

layer(Memory.layer().pipe(Layer.provide(Digest.layerWebCrypto)))('Memory', (it) => {
    storageCases(it);

    it.effect.each([
        { operation: 'endpoint', attempt: ObjectStorage.use((storage) => storage.endpoint), subject: {} },
        { operation: 'abort', attempt: ObjectStorage.use((storage) => storage.abortUpload('k', 'upload')), subject: { key: 'k' } },
        { operation: 'sign', attempt: ObjectStorage.use((storage) => storage.sign(Presigned.Request.cases.GetObject.make({ key: 'k' }))), subject: { key: 'k' } },
    ] as const)(
        'refuses $operation as unsupported, reporting the key where it has one',
        Effect.fnUntraced(function* ({ operation, attempt, subject }) {
            const error = yield* Effect.flip(attempt);
            assert.deepStrictEqual(error[ErrorReporter.attributes], { operation, reason: 'Unsupported', ...subject });
        }),
    );
});
