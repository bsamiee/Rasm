import { layer } from '@effect/platform-node/NodeServices';
import { assert } from '@effect/vitest';
import { InDesignInterface } from '@rasm/indesign/interface';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { Array, Effect, Path } from 'effect';
import { vi } from 'vitest';
import { FakeInDesign } from '#/fake-indesign';

// --- [FIXTURES] ------------------------------------------------------------------------

const AREA = [
    ['MenuActions', 'Application'],
    ['MenuActions', 'Type'],
] as const;

const bind = (id: string, keys: string, context: string = 'DefaultContext') => `<shortcut><action-id value="${id}"></action-id><context>${context}</context><string>${keys}</string></shortcut>`;

const installMenu = Effect.fnUntraced(function* (actions: readonly { readonly id: number; readonly name: string; readonly enabled: boolean; readonly checked: boolean }[], keyboardShortcutSet: string, sets: Parameters<typeof temporaryFolder>[0]) {
    const [{ app }, path, root] = yield* Effect.all([FakeInDesign, Path.Path, temporaryFolder(sets)]);
    const actionObjects = Array.map(actions, (action, index) => FakeInDesign.domObject('MenuAction', `/menuAction[${index}]`, Object.assign(action, { invoke: () => undefined })));
    Object.assign(app, {
        constructorName: 'Application',
        panels: { constructorName: 'Panels' },
        menuActions: { constructorName: 'MenuActions', everyItem: () => ({ area: Array.map(actionObjects, () => 'Type'), id: Array.map(actionObjects, ({ id }) => id) }), itemByID: (id: number) => actionObjects.find((action) => action.id === id) },
        generalPreferences: { keyboardShortcutSet },
        doScript: () => [path.join(root, 'settings'), path.join(root, 'presets'), 'en_US'],
    });
    return actionObjects;
});

// --- [TESTS] ---------------------------------------------------------------------------

FakeInDesign.suite('InDesignInterface', (it) => {
    it.effect(
        'reads the tool hint as text, decoding entities, collapsing whitespace, and keeping its line breaks',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            Object.assign(app, { constructorName: 'Application', panels: { constructorName: 'Panels' }, menuActions: { constructorName: 'MenuActions' }, toolBoxTools: { currentTool: 'SELECTION_TOOL', currentToolName: 'Selection Tool', currentToolHint: '<b> Move&nbsp; &amp; scale </b><br> Hold <em> Shift </em>' } });
            const { pointer } = yield* InDesignInterface.describe({ within: [['toolbar', 'tool']] });
            assert.include(pointer, { tool: 'Selection Tool', help: 'Move & scale\nHold Shift' });
        }, Effect.provide(layer)),
    );

    it.effect(
        'describes a stylistic set menu action without reading its enabled or checked state, which crashes InDesign',
        Effect.fnUntraced(function* () {
            const crash = vi.fn<() => never>(() => {
                throw new Error('InDesign crashed');
            });
            const [action] = yield* installMenu(
                [
                    {
                        id: 26_996,
                        name: 'Stylistic Set 1',
                        get enabled() {
                            return crash();
                        },
                        get checked() {
                            return crash();
                        },
                    },
                ],
                'Default',
                { 'presets/InDesign Shortcut Sets/en_US/Default.indk': '<shortcut-set/>' },
            );
            const described = yield* InDesignInterface.describe({ within: AREA });
            assert.deepStrictEqual(described.containers[0]?.controls, [{ locator: [...AREA, ['MenuAction', `${action?.toSpecifier()}`]], kind: 'item', label: { text: 'Stylistic Set 1' } }]);
            assert.isEmpty(crash.mock.calls);
        }, Effect.provide(layer)),
    );

    it.effect(
        'names the key of each menu action in the set the person uses, the first where an action has two, leaving out one no Mac key matches',
        Effect.fnUntraced(function* () {
            const actions = [24_350, 42_248, 11_024, 272, 24_332, 24_331].map((id) => ({ id, name: `Action ${id}`, enabled: true, checked: false }));
            const rows = [bind('0x5F00 + 30', 'Shift+P'), bind('0xa500 + 8', 'Cmd+#Keyboard_Page Down', 'TextContext'), bind('0x2b00 + 16', '/'), bind('0x2b00 + 16', '#Keyboard_Num /'), bind('0x100 + 16', 'Cmd+#Keyboard_Del_Mac'), bind('0x5f00 + 12', '#Keyboard_F21'), bind('0x5f00 + 11', 'Ctrl+Cmd+H')];
            yield* installMenu(actions, 'Mine', { 'presets/InDesign Shortcut Sets/en_US/Default.indk': `<shortcut-set>${bind('0x5F00 + 30', 'Z')}</shortcut-set>`, 'settings/InDesign Shortcut Sets/Mine.indk': `<shortcut-set>${rows.join('')}</shortcut-set>` });
            const described = yield* InDesignInterface.describe({ within: AREA });
            assert.deepStrictEqual(
                described.containers.flatMap(({ controls }) => Array.map(controls, ({ shortcut }) => shortcut)),
                [{ key: 'p', modifiers: ['shift'] }, undefined, { key: '/', modifiers: [] }, { key: 'forwardDelete', modifiers: ['command'] }, undefined, { key: 'h', modifiers: ['control', 'command'] }],
            );
        }, Effect.provide(layer)),
    );
});
