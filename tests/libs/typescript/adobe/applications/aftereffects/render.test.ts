import { assert, layer } from '@effect/vitest';
import { render } from '@rasm/aftereffects/render';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { hostValue } from '@rasm/testing/adobe/host-value';
import { Effect } from 'effect';
import { vi } from 'vitest';
import { FakeAfterEffects, afterEffectsTestLayer } from '#/fake-after-effects';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WRITTEN = hostValue<Parameters<typeof render>[1]>({ nativePath: '/plugin/frame.png' });

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(afterEffectsTestLayer, { buildPerTest: true })('render', (it) => {
    it.effect(
        'saves the frame at the current time in full resolution, then restores the preview resolution',
        Effect.fnUntraced(function* () {
            const { comp } = yield* FakeAfterEffects;
            const preview = comp.resolutionFactor;
            yield* render(yield* Specifier.parse('/project/item[0]'), WRITTEN);
            assert.deepStrictEqual(comp.frames, [{ time: comp.time, path: WRITTEN.nativePath, resolution: [1, 1] }]);
            assert.deepStrictEqual(comp.resolutionFactor, preview);
        }),
    );

    it.effect(
        'restores the preview resolution of a composition that cannot save its frame',
        Effect.fnUntraced(function* () {
            const { comp } = yield* FakeAfterEffects;
            const preview = comp.resolutionFactor;
            vi.spyOn(comp, 'saveFrameToPng').mockImplementation(() => {
                throw new Error('disk is full');
            });
            const failed = yield* Effect.flip(render(yield* Specifier.parse('/project/item[0]'), WRITTEN));
            assert.instanceOf(failed, ObjectModelError);
            assert.strictEqual(failed.reason._tag, 'Refused');
            assert.deepStrictEqual(comp.resolutionFactor, preview);
        }),
    );

    it.effect(
        'refuses a folder, which has no frame',
        Effect.fnUntraced(function* () {
            const failed = yield* Effect.flip(render(yield* Specifier.parse('/project/item[2]'), WRITTEN));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual([failed.reason._tag, failed.subject], ['Missing', 'CompItem']);
        }),
    );
});
