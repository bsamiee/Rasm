import { assert, layer } from '@effect/vitest';
import { toolbar } from '@rasm/illustrator/workspace/toolbar';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Effect, Schema } from 'effect';
import { vi } from 'vitest';
import { FakeIllustrator, illustratorTestLayer } from '#/fake-illustrator';

// --- [TESTS] ---------------------------------------------------------------------------

layer(illustratorTestLayer, { buildPerTest: true })('toolbar', (it) => {
    it.effect(
        'reads the tool it selected',
        Effect.fnUntraced(function* () {
            yield* toolbar.select('Adobe Brush Tool');
            assert.strictEqual((yield* toolbar.current).id, 'Adobe Brush Tool');
        }),
    );

    it.effect(
        'refuses an empty tool name from the application',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeIllustrator;
            app.selectedTool = '';
            assert.instanceOf(yield* Effect.flip(toolbar.current), Schema.SchemaError);
        }),
    );

    it.effect(
        'names the tool the application would not select',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeIllustrator;
            vi.spyOn(app, 'selectTool').mockImplementation(() => {
                throw new Error('no such tool');
            });
            const failed = yield* toolbar.select('Adobe Missing Tool').pipe(Effect.asVoid, Effect.flip);
            assert.instanceOf(failed, ObjectModelError);
            assert.strictEqual(failed.reason._tag, 'Refused');
            assert.include(failed.subject, 'Adobe Missing Tool');
        }),
    );
});
