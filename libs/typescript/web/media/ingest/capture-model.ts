import { Effect } from 'effect';
import { MediaError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const captureModel = Effect.fn('captureModel')(function* (file: File, width: number) {
    yield* Effect.tryPromise({ try: () => import('@google/model-viewer'), catch: MediaError.from({ _tag: 'Unavailable' }, '@google/model-viewer') });
    const url = yield* Effect.acquireRelease(
        Effect.sync(() => URL.createObjectURL(file)),
        (held) => Effect.sync(() => URL.revokeObjectURL(held)),
    );
    const element = yield* Effect.acquireRelease(
        Effect.sync(() => {
            const created = document.createElement('model-viewer');
            const side = `${width / devicePixelRatio}px`;
            created.loading = 'eager';
            created.src = url;
            Object.assign(created.style, { position: 'fixed', insetBlockStart: '0', insetInlineStart: '0', inlineSize: side, blockSize: side, opacity: '0', pointerEvents: 'none' });
            document.body.append(created);
            return created;
        }),
        (created) => Effect.sync(() => created.remove()),
    );
    yield* Effect.callback<void, MediaError>((resume, signal) => {
        element.addEventListener('load', () => resume(Effect.void), { signal });
        element.addEventListener('error', () => resume(MediaError.of({ _tag: 'Unreadable' }, file.name)), { signal });
    });
    return yield* Effect.tryPromise({ try: () => element.toBlob({ mimeType: 'image/png', idealAspect: true }), catch: MediaError.from({ _tag: 'Unreadable' }, file.name) });
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { captureModel };
