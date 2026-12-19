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
        'saves only the requested composition in full resolution and restores its preview',
        Effect.fnUntraced(function* () {
            const { comp, other } = yield* FakeAfterEffects;
            yield* render(yield* Specifier.parse('/project/item[@id=31]'), WRITTEN);
            assert.deepStrictEqual([comp.frames, other.frames, other.resolutionFactor], [[], [{ time: 13.25, path: WRITTEN.nativePath, resolution: [1, 1] }], [3, 5]]);
        }),
    );

    it.effect.each([
        { stage: 'starting the save', save: (fail: () => never) => fail() },
        { stage: 'waiting for the save', save: (fail: () => never) => ({ wait: fail }) },
    ])(
        'restores the preview resolution when $stage fails',
        Effect.fnUntraced(function* ({ save }) {
            const { comp } = yield* FakeAfterEffects;
            const cause = new Error('disk is full');
            vi.spyOn(comp, 'saveFrameToPng').mockImplementation(
                save.bind(undefined, () => {
                    throw cause;
                }),
            );
            const failed = yield* Effect.flip(render(yield* Specifier.parse('/project/item[0]'), WRITTEN));
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason._tag, failed.cause, comp.frames, comp.resolutionFactor], ['Refused', cause, [], [2, 4]]);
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
