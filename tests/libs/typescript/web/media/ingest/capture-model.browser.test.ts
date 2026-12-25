import { assert, it, vi } from '@effect/vitest';
import { captureModel } from '@rasm/web-media/ingest/capture-model';
import { Effect, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const triangle = {
    asset: { version: '2.0' },
    scene: 0,
    scenes: [{ nodes: [0] }],
    nodes: [{ mesh: 0 }],
    meshes: [{ primitives: [{ attributes: { POSITION: 0 } }] }],
    buffers: [{ byteLength: 36, uri: `data:application/octet-stream;base64,${Schema.encodeSync(Schema.Uint8ArrayFromBase64)(new Uint8Array(Float32Array.of(0, 0, 0, 1, 0, 0, 0, 1, 0).buffer))}` }],
    bufferViews: [{ buffer: 0, byteLength: 36 }],
    accessors: [{ bufferView: 0, componentType: 5126, count: 3, type: 'VEC3', min: [0, 0, 0], max: [1, 1, 0] }],
};

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'paints a glTF triangle into a transparent PNG',
    Effect.fnUntraced(function* () {
        const captured = yield* captureModel(new File([yield* Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown))(triangle)], 'triangle.gltf', { type: 'model/gltf+json' }), 64);
        const bitmap = yield* Effect.acquireRelease(
            Effect.promise(() => createImageBitmap(captured)),
            (image) => Effect.sync(() => image.close()),
        );
        const context = yield* Effect.fromNullishOr(new OffscreenCanvas(bitmap.width, bitmap.height).getContext('2d'));
        context.drawImage(bitmap, 0, 0);
        const opaque = context.getImageData(0, 0, bitmap.width, bitmap.height).data.filter((sample, index) => index % 4 === 3 && sample > 0).length / (bitmap.width * bitmap.height);

        assert.strictEqual(captured.type, 'image/png');
        assert.isAtMost(Math.max(bitmap.width, bitmap.height), 64);
        assert.isAbove(opaque, 0);
        assert.isBelow(opaque, 0.5);
        assert.isNull(document.querySelector('model-viewer'));
    }),
);

it.effect(
    'refuses a file that holds no model and removes the viewer it opened',
    Effect.fnUntraced(function* () {
        using logged = vi.spyOn(console, 'error').mockReturnValue(undefined);
        const refused = yield* Effect.flip(captureModel(new File(['no model'], 'broken.glb', { type: 'model/gltf-binary' }), 64));

        assert.deepInclude(refused, { reason: { _tag: 'Unreadable' }, subject: 'broken.glb' });
        assert.strictEqual(logged.mock.calls.length, 1);
        assert.isNull(document.querySelector('model-viewer'));
    }),
);
