import { assert, it } from '@effect/vitest';
import { Effect } from 'effect';
import { vi } from 'vitest';
import { Host } from '#/fake-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const { dom, hosted } = Host;
const { Controls } = await import('@rasm/indesign/workspace/controls');

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('strips markup, decodes entities, compresses whitespace and preserves toolbar hint line breaks', () =>
    hosted(
        Effect.gen(function* () {
            assert.deepStrictEqual(yield* Controls.toolbar.current, { id: 'SELECTION_TOOL', label: 'Selection Tool', help: 'Move & scale\nHold Shift' });
        }),
        { toolBoxTools: { currentTool: 'SELECTION_TOOL', currentToolName: 'Selection Tool', currentToolHint: '<b> Move&nbsp; &amp; scale </b><br> Hold <em> Shift </em>' } },
    ),
);

it.effect('does not touch enabled or checked fields of stylistic-set menu actions', () => {
    const crash = vi.fn<() => never>(() => {
        throw new Error('would crash');
    });
    const action = dom('MenuAction', '/menuAction[@id=26996]', {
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
    const menuActions = { constructorName: 'MenuActions', everyItem: () => ({ area: ['Type'], id: [26_996] }), itemByID: () => action };
    return hosted(
        Effect.gen(function* () {
            const located = yield* Controls.workspace.describe({
                within: [
                    ['MenuActions', 'Application'],
                    ['MenuActions', 'Type'],
                ],
            });
            assert.deepStrictEqual(located.containers[0]?.controls, [
                {
                    locator: [
                        ['MenuActions', 'Application'],
                        ['MenuActions', 'Type'],
                        ['MenuAction', '/menuAction[@id=26996]'],
                    ],
                    kind: 'item',
                    label: { text: 'Stylistic Set 1' },
                },
            ]);
            assert.strictEqual(crash.mock.calls.length, 0);
        }),
        { constructorName: 'Application', menuActions, panels: { constructorName: 'Panels' } },
    );
});
