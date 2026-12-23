import { assert, layer } from '@effect/vitest';
import { Controls } from '@rasm/indesign/workspace/controls';
import { Effect } from 'effect';
import { vi } from 'vitest';
import { FakeInDesign, inDesignTestLayer } from '#/fake-indesign';

// --- [TESTS] ---------------------------------------------------------------------------

layer(inDesignTestLayer, { buildPerTest: true })('Controls', (it) => {
    it.effect(
        'reads the tool hint as text, decoding entities, collapsing whitespace, and keeping its line breaks',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            Object.assign(app, { toolBoxTools: { currentTool: 'SELECTION_TOOL', currentToolName: 'Selection Tool', currentToolHint: '<b> Move&nbsp; &amp; scale </b><br> Hold <em> Shift </em>' } });
            assert.deepStrictEqual(yield* Controls.toolbar.current, { id: 'SELECTION_TOOL', label: 'Selection Tool', help: 'Move & scale\nHold Shift' });
        }),
    );

    it.effect(
        'describes a stylistic set menu action without reading its enabled or checked state, which crashes InDesign',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            const crash = vi.fn<() => never>(() => {
                throw new Error('InDesign crashed');
            });
            const action = FakeInDesign.domObject('MenuAction', '/menuAction[@id=26996]', {
                id: 26_996,
                invoke: () => undefined,
                name: 'Stylistic Set 1',
                get enabled() {
                    return crash();
                },
                get checked() {
                    return crash();
                },
            });
            Object.assign(app, { constructorName: 'Application', panels: { constructorName: 'Panels' }, menuActions: { constructorName: 'MenuActions', everyItem: () => ({ area: ['Type'], id: [action.id] }), itemByID: () => action } });
            const area = [
                ['MenuActions', 'Application'],
                ['MenuActions', 'Type'],
            ] as const;
            const described = yield* Controls.workspace.describe({ within: area });
            assert.deepStrictEqual(described.containers[0]?.controls, [{ locator: [...area, ['MenuAction', action.toSpecifier()]], kind: 'item', label: { text: 'Stylistic Set 1' } }]);
            assert.isEmpty(crash.mock.calls);
        }),
    );
});
