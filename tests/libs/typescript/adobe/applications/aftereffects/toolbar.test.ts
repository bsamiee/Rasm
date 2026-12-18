import { assert, it } from '@effect/vitest';
import { toolbar } from '@rasm/aftereffects/toolbar';
import { Effect } from 'effect';
import { Host } from '#/fake-application';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('selects a tool by name and reads the resulting tool rather than the previous tool', () => {
    const { app, run } = Host.hosted();
    return Effect.gen(function* () {
        const available = yield* toolbar.listed;
        const initial = yield* toolbar.current;
        yield* toolbar.select('Tool_Arrow');
        const selected = yield* toolbar.current;
        const invalid = yield* Effect.flip(toolbar.select('Tool_Hand'));
        assert.deepStrictEqual(available, [
            { id: 'Tool_Pen', label: 'Tool_Pen' },
            { id: 'Tool_Arrow', label: 'Tool_Arrow' },
        ]);
        assert.deepStrictEqual([initial.id, selected.id, app.project.toolType, invalid.reason._tag], ['Tool_Pen', 'Tool_Arrow', 13, 'Missing']);
    }).pipe(run);
});
