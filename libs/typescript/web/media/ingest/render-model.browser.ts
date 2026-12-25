import type { ModelViewerElement } from '@google/model-viewer';
import { Effect } from 'effect';
import { WebMediaError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const renderModel = Effect.fn('renderModel')(function* (
    file: File,
    { width = 1024, ...scene }: { readonly width?: number | undefined } & Partial<Pick<(typeof ModelViewerElement)['prototype'], 'cameraOrbit' | 'cameraTarget' | 'environmentImage' | 'exposure' | 'fieldOfView' | 'orientation' | 'shadowIntensity' | 'shadowSoftness' | 'skyboxImage' | 'variantName'>> = {},
) {
    yield* Effect.tryPromise({ try: () => import('@google/model-viewer'), catch: WebMediaError.from({ _tag: 'Unavailable' }, '@google/model-viewer') });
    const src = yield* Effect.acquireRelease(
        Effect.sync(() => URL.createObjectURL(file)),
        (held) => Effect.sync(() => URL.revokeObjectURL(held)),
    );
    const element = yield* Effect.acquireRelease(
        Effect.sync(() => {
            const created = Object.assign(document.createElement('model-viewer'), scene, { loading: 'eager', src });
            const side = `${width / devicePixelRatio}px`;
            Object.assign(created.style, { position: 'fixed', insetBlockStart: '0', insetInlineStart: '0', inlineSize: side, blockSize: side, opacity: '0', pointerEvents: 'none' });
            document.body.append(created);
            return created;
        }),
        (created) => Effect.sync(() => created.remove()),
    );
    const unreadable = WebMediaError.from({ _tag: 'Unreadable' }, file.name);
    yield* Effect.callback<void, WebMediaError>((resume, signal) => {
        element.addEventListener('load', () => resume(Effect.void), { signal });
        element.addEventListener('error', (event) => resume(unreadable(event instanceof CustomEvent ? event.detail : event)), { signal });
    });
    return yield* Effect.tryPromise({ try: () => element.toBlob({ mimeType: 'image/png', idealAspect: true }), catch: unreadable });
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { renderModel };
