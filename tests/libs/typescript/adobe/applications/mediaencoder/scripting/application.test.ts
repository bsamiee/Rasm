import { assert, layer } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { MediaEncoder } from '@rasm/mediaencoder/scripting/application';
import { Specifier } from '@rasm/object-model/specifier';
import { Effect, Option, Struct } from 'effect';
import { vi } from 'vitest';
import { FakeMediaEncoder, mediaEncoderTestLayer } from '#/fake-media-encoder';

// --- [TESTS] ---------------------------------------------------------------------------

layer(mediaEncoderTestLayer, { buildPerTest: true })('MediaEncoder', (it) => {
    it.effect('answers a script returning a job with its group and batch item ids', () =>
        Effect.map(MediaEncoder.execute('(function () { return resolve(\'/renderJob[@batchItemID="j1"]\'); })'), (answer) => assertSome(answer, { type: 'RenderJob', specifier: '/renderJobGroup[@id="g1"]/renderJob[@batchItemID="j1"]', valid: true })),
    );

    it.effect(
        'resolves a job by its ids and a progress item by its index',
        Effect.fnUntraced(function* () {
            const [{ containment }, { job, progressItems }] = yield* Effect.all([MediaEncoder, FakeMediaEncoder]);
            const resolved = yield* Effect.forEach(['/renderJobGroup[@id="g1"]/renderJob[@batchItemID="j1"]', '/progressCategory[@id="p2"]/progressItem[1]'], (path) => Effect.flatMap(Specifier.parse(path), containment.resolve));
            assert.deepStrictEqual(resolved, [job, progressItems[1]]);
        }),
    );

    it.effect(
        'references a preset, which has no key, by its index over every format',
        Effect.fnUntraced(function* () {
            const [{ containment }, { presets }] = yield* Effect.all([MediaEncoder, FakeMediaEncoder]);
            assertSome(Option.all(presets.map((preset) => Option.map(containment.reference(preset), Struct.get('specifier')))), ['/preset[0]', '/preset[1]']);
        }),
    );

    it.effect(
        'finds nothing in a collection the application answers in another shape',
        Effect.fnUntraced(function* () {
            const [{ containment }, { ProgressCategoryContainer, PresetManager }] = yield* Effect.all([MediaEncoder, FakeMediaEncoder]);
            vi.spyOn(ProgressCategoryContainer, 'getContainer').mockReturnValue({ getAllProgressCategories: () => ({}) });
            vi.spyOn(PresetManager, 'getPresetsForFormat').mockReturnValue({});
            const failed = yield* Effect.forEach(['/progressCategory[0]', '/preset[0]'], (path) => Specifier.parse(path).pipe(Effect.flatMap((specifier) => Effect.flip(containment.resolve(specifier)))));
            assert.deepStrictEqual(
                failed.map(({ reason, subject }) => [reason._tag, subject]),
                [
                    ['Missing', 'progressCategory'],
                    ['Missing', 'preset'],
                ],
            );
        }),
    );
});
