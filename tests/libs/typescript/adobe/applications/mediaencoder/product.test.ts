import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { MediaEncoderProduct } from '@rasm/mediaencoder/product.node';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { Effect, Path } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'reads its classes out of the bundle of an installed application, and refuses without one',
    Effect.fnUntraced(function* () {
        const path = yield* Path.Path;
        const root = yield* temporaryFolder({ 'Adobe Media Encoder.app/Contents/Resources/json/ScriptingAPIManifest.json': '[{ "name": "RenderJob", "properties": null, "methods": null }]' });
        const { index } = yield* MediaEncoderProduct.declarations({ url: yield* path.toFileUrl(path.join(root, 'Adobe Media Encoder.app/')) });
        assert.deepStrictEqual(index.classes, ['RenderJob']);
        assert.strictEqual((yield* Effect.flip(MediaEncoderProduct.declarations()))._tag, 'NoSuchElementError');
    }, Effect.provide(layer)),
);
