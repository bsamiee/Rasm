import { assert, describe, it } from '@effect/vitest';
import { readIllustratorShortcuts } from '@rasm/illustrator/workspace/shortcuts.node';
import { Effect, Schema } from 'effect';
import { Fixture } from '#/installed-application';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CUSTOM_PREFS = '/plugin { /KBSCShortcutFile { /IsPreset 0 /FileName [ 6 4d7953657473 ] } }';
const CONFIGS = { [`${Fixture.settings}/.runConfig`]: Fixture.ran, [`${Fixture.settings}/Adobe Illustrator Prefs`]: CUSTOM_PREFS };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(readIllustratorShortcuts, () => {
    it.effect('reads only tool rows from the chosen installed preset, including an unbound tool', () =>
        Effect.map(readIllustratorShortcuts(Fixture.preset.product).pipe(Fixture.withPreferences(Fixture.preset.preferences)), ({ rows }) =>
            assert.sameDeepMembers(
                [...rows],
                [
                    ['Adobe Brush Tool', { shortcut: { key: 'b', modifiers: [] } }],
                    ['Adobe Select Tool', { shortcut: { key: 'v', modifiers: [] } }],
                    ['Adobe Width Tool', { shortcut: { key: 'w', modifiers: ['shift'] } }],
                    ['Adobe Toggle Drawing Mode', { shortcut: { key: 'd', modifiers: ['shift'] } }],
                    ['Adobe Direct Object Select Tool', {}],
                ],
            ),
        ),
    );

    it.effect(
        'decodes custom shortcut sets beside preferences rather than installed presets',
        Effect.fnUntraced(function* () {
            const { product, preferences } = yield* Fixture.layout({
                ...CONFIGS,
                [`${Fixture.settings}/MySets.kys`]: `/Tools {
                /Plain { /Modifiers 0 /Key 126 }
                /Command { /Modifiers 64 /Key 67 }
                /Option { /Modifiers 128 /Key 120 }
                /All { /Modifiers 224 /Key 9 }
                /Space { /Modifiers 32 /Key 32 }
                /F1 { /Modifiers 0 /Key 14 }
                /F12 { /Modifiers 0 /Key 25 }
            }`,
                'Applications/Adobe Illustrator (Beta)/Presets.localized/en_US/Keyboard Shortcuts/MySets.kys': '/Tools { /Wrong { /Modifiers 0 /Key 90 } }',
            });
            const { rows } = yield* readIllustratorShortcuts(product).pipe(Fixture.withPreferences(preferences));
            assert.sameDeepMembers(
                [...rows],
                [
                    ['Plain', { shortcut: { key: '~', modifiers: [] } }],
                    ['Command', { shortcut: { key: 'c', modifiers: ['command'] } }],
                    ['Option', { shortcut: { key: 'x', modifiers: ['option'] } }],
                    ['All', { shortcut: { key: 'tab', modifiers: ['shift', 'command', 'option'] } }],
                    ['Space', { shortcut: { key: ' ', modifiers: ['shift'] } }],
                    ['F1', { shortcut: { key: 'f1', modifiers: [] } }],
                    ['F12', { shortcut: { key: 'f12', modifiers: [] } }],
                ],
            );
        }),
    );

    it.effect.each([
        { form: 'a named but missing shortcut file', prefs: CUSTOM_PREFS },
        { form: 'an absent shortcut preference', prefs: '/plugin {}' },
    ])(
        'returns no rows for $form',
        Effect.fnUntraced(function* ({ prefs }) {
            const { product, preferences } = yield* Fixture.layout({ ...CONFIGS, [`${Fixture.settings}/Adobe Illustrator Prefs`]: prefs });
            assert.deepStrictEqual(yield* readIllustratorShortcuts(product).pipe(Fixture.withPreferences(preferences)), { rows: [] });
        }),
    );

    it.effect.each([
        { modifiers: 225, key: 0, diagnostic: 'modifier bits' },
        { modifiers: 0, key: 1, diagnostic: 'character code' },
        { modifiers: 0, key: 127, diagnostic: 'character code' },
    ])(
        'rejects modifiers=$modifiers key=$key',
        Effect.fnUntraced(function* ({ modifiers, key, diagnostic }) {
            const { product, preferences } = yield* Fixture.layout({ ...CONFIGS, [`${Fixture.settings}/MySets.kys`]: `/Tools { /Invalid { /Modifiers ${modifiers} /Key ${key} } }` });
            const error = yield* Effect.flip(readIllustratorShortcuts(product).pipe(Fixture.withPreferences(preferences)));
            assert.instanceOf(error, Schema.SchemaError);
            assert.include(error.message, diagnostic);
        }),
    );
});
