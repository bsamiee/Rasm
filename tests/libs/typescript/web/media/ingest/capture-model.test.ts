import { it } from '@effect/vitest';
import { captureModel } from '@rasm/web-media/ingest/capture-model';
import { Effect } from 'effect';
import { expect, vi } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

it('classifies a missing model-viewer host without allocating an object URL', async () => {
    using createUrl = vi.spyOn(URL, 'createObjectURL');
    const file = new File(['glTF'], 'model.glb', { type: 'model/gltf-binary' });
    const failure = await captureModel(file, 600).pipe(Effect.flip, Effect.runPromise);

    expect(failure).toMatchObject({ reason: { _tag: 'Unavailable' }, subject: '@google/model-viewer' });
    expect(createUrl).not.toHaveBeenCalled();
});
