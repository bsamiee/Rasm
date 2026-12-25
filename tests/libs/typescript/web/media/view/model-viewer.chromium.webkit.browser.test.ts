import '@rasm/web-media/view/model-viewer.css';
import { assert, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { MediaAsset } from '@rasm/web-media/asset';
import { ModelViewer } from '@rasm/web-media/view/model-viewer';
import { Cause, Effect, Schema } from 'effect';
import { BrowserHost } from 'effect/ui/html';

// --- [FIXTURES] ------------------------------------------------------------------------

const scene = { asset: { version: '2.0' }, scene: 0, scenes: [{ nodes: [0] }], nodes: [{ mesh: 0 }] };

const corners = { componentType: 5126, count: 3, type: 'VEC3', min: [0, 0, 0], max: [1, 1, 0] };

const encoded = (byteLength: number, bytes: string) => ({ byteLength, uri: `data:application/octet-stream;base64,${bytes}` });

const triangles = {
    KHR_draco_mesh_compression: {
        ...scene,
        buffers: [encoded(70, 'RFJBQ08CAgEBAAAAAwEAAQAAAQf/AREB/wAAAQAJAwAAAAAAgD8AAAAAAAAAAAAAAAAAAIA/AAAAAAAAAAAAAAAAAAAAAA==')],
        bufferViews: [{ buffer: 0, byteLength: 70 }],
        accessors: [corners, { componentType: 5125, count: 3, type: 'SCALAR' }],
        meshes: [{ primitives: [{ attributes: { POSITION: 0 }, indices: 1, extensions: { KHR_draco_mesh_compression: { bufferView: 0, attributes: { POSITION: 0 } } } }] }],
    },
    EXT_meshopt_compression: {
        ...scene,
        buffers: [encoded(67, 'oAAAATwAAAD//wE8AAAAfn0AAAEMAAAA/wEMAAAAfgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=='), { byteLength: 36, extensions: { EXT_meshopt_compression: { fallback: true } } }],
        bufferViews: [{ buffer: 1, byteLength: 36, byteStride: 12, extensions: { EXT_meshopt_compression: { buffer: 0, byteLength: 67, byteStride: 12, count: 3, mode: 'ATTRIBUTES' } } }],
        accessors: [{ ...corners, bufferView: 0 }],
        meshes: [{ primitives: [{ attributes: { POSITION: 0 } }] }],
    },
};

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each(['KHR_draco_mesh_compression', 'EXT_meshopt_compression'] as const)(
    'opens a model with %s and asks no other origin for its decoder',
    Effect.fnUntraced(function* (extension) {
        const container = yield* attachElement('main');
        const model = yield* Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown))({ ...triangles[extension], extensionsUsed: [extension], extensionsRequired: [extension] });
        const src = yield* Effect.acquireRelease(
            Effect.sync(() => URL.createObjectURL(new Blob([model], { type: 'model/gltf+json' }))),
            (url) => Effect.sync(() => URL.revokeObjectURL(url)),
        );
        yield* BrowserHost.mountEffect(ModelViewer, { model: MediaAsset.cases.model.make({ mime: 'model/gltf+json', poster: [] }), src, alt: 'Triangle', ar: false }, container, { head: false });
        const viewer = yield* Effect.fromNullishOr(container.querySelector('model-viewer'));
        yield* Effect.callback<void, Cause.UnknownError>((resume, signal) => {
            viewer.addEventListener('load', () => resume(Effect.void), { signal });
            viewer.addEventListener('error', (event) => resume(Effect.fail(new Cause.UnknownError(event, `${extension} does not open`))), { signal });
        });

        const asked = performance.getEntriesByType('resource').map(({ name }) => new URL(name).origin);

        assert.isEmpty(asked.filter((origin) => origin !== location.origin && origin !== 'null'));
    }),
);
