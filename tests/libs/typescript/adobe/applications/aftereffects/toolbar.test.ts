import { assert, layer } from '@effect/vitest';
import { toolbar } from '@rasm/aftereffects/toolbar';
import { SearchError } from '@rasm/search/errors';
import { Effect, Struct } from 'effect';
import { FakeAfterEffects, afterEffectsTestLayer } from '#/fake-after-effects';

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(afterEffectsTestLayer, { buildPerTest: true })('toolbar', (it) => {
    it.effect('lists each tool the application declares', () => Effect.map(toolbar.listed, (tools) => assert.sameMembers(tools.map(Struct.get('id')), ['Tool_Pen', 'Tool_Arrow'])));

    it.effect(
        'reads the tool it selected',
        Effect.fnUntraced(function* () {
            yield* toolbar.select('Tool_Arrow');
            assert.strictEqual((yield* toolbar.current).id, 'Tool_Arrow');
        }),
    );

    it.effect(
        'refuses a tool the application does not declare and keeps the selected one',
        Effect.fnUntraced(function* () {
            const selected = yield* toolbar.current;
            const failed = yield* Effect.flip(toolbar.select('Tool_Hand'));
            assert.instanceOf(failed, SearchError);
            assert.strictEqual(failed.reason._tag, 'Missing');
            assert.deepStrictEqual(yield* toolbar.current, selected);
        }),
    );

    it.effect(
        'reads no tool from a type the application does not declare',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeAfterEffects;
            Object.assign(app.project, { toolType: 8 });
            assert.strictEqual((yield* Effect.flip(toolbar.current)).reason._tag, 'Missing');
        }),
    );
});
