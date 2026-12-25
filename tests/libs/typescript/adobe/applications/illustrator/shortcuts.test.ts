import { basename } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { PreferencesFolder } from '@rasm/adobe-installation/preferences-folder';
import { readIllustratorShortcuts } from '@rasm/illustrator/shortcuts.node';
import { Effect, FileSystem, Schema } from 'effect';
import { vi } from 'vitest';
import { installIllustrator } from '#/install-illustrator';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readRows = Effect.fnUntraced(function* (...files: Parameters<typeof installIllustrator>) {
    const { product, preferences } = yield* installIllustrator(...files);
    const { rows } = yield* readIllustratorShortcuts(product).pipe(Effect.provideService(PreferencesFolder, preferences));
    return rows;
});

// --- [FIXTURES] ------------------------------------------------------------------------

const PRESET_CHOSEN = { 'Adobe Illustrator Prefs': '/plugin { /KBSCShortcutFile { /IsPreset 1 /FileName [ 6 4d7953657473 ] } }' };
const CUSTOM_CHOSEN = { 'Adobe Illustrator Prefs': '/plugin { /KBSCShortcutFile { /IsPreset 0 /FileName [ 6 4d7953657473 ] } }' };

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer)('readIllustratorShortcuts', (suite) => {
    suite.effect.each([
        { chosen: 'installed preset', settings: { ...PRESET_CHOSEN, 'MySets.kys': '/Tools { /Custom { /Modifiers 0 /Key 90 } }' }, tool: 'Installed' },
        { chosen: 'custom set beside the preferences', settings: { ...CUSTOM_CHOSEN, 'MySets.kys': '/Tools { /Custom { /Modifiers 0 /Key 90 } }' }, tool: 'Custom' },
    ])('reads the tools, and no menus, of the $chosen', ({ settings, tool }) => Effect.map(readRows(settings, { 'MySets.kys': '/Menus { /cut2 { /Modifiers 64 /Key 88 } } /Tools { /Installed { /Modifiers 0 /Key 90 } }' }), (rows) => assert.deepStrictEqual(rows, [[tool, { shortcut: { key: 'z', modifiers: [] } }]])));

    suite.effect.each([
        { modifiers: 0, code: 126, held: { shortcut: { key: '~', modifiers: [] } } },
        { modifiers: 0, code: 32, held: { shortcut: { key: ' ', modifiers: [] } } },
        { modifiers: 32, code: 68, held: { shortcut: { key: 'd', modifiers: ['shift'] } } },
        { modifiers: 64, code: 67, held: { shortcut: { key: 'c', modifiers: ['command'] } } },
        { modifiers: 128, code: 120, held: { shortcut: { key: 'x', modifiers: ['option'] } } },
        { modifiers: 224, code: 9, held: { shortcut: { key: 'tab', modifiers: ['shift', 'command', 'option'] } } },
        { modifiers: 0, code: 14, held: { shortcut: { key: 'f1', modifiers: [] } } },
        { modifiers: 0, code: 25, held: { shortcut: { key: 'f12', modifiers: [] } } },
        { modifiers: 0, code: 0, held: {} },
    ] as const)('reads modifiers $modifiers and key $code as $held', ({ modifiers, code, held }) =>
        Effect.map(readRows({ ...CUSTOM_CHOSEN, 'MySets.kys': `/Tools { /Adobe\\ Brush\\ Tool { /Modifiers ${modifiers} /Key ${code} } }` }), (rows) => assert.deepStrictEqual<readonly unknown[]>(rows, [['Adobe Brush Tool', held]])),
    );

    suite.effect(
        'opens the preferences and the chosen set once each',
        Effect.fnUntraced(function* () {
            const files = yield* FileSystem.FileSystem;
            const { product, preferences } = yield* installIllustrator({ ...CUSTOM_CHOSEN, 'MySets.kys': '/Tools {}' });
            const readFileString = vi.fn<FileSystem.FileSystem['readFileString']>(files.readFileString);
            yield* readIllustratorShortcuts(product).pipe(Effect.provideService(FileSystem.FileSystem, { ...files, readFileString }), Effect.provideService(PreferencesFolder, preferences));
            assert.sameMembers(
                readFileString.mock.calls.map(([file]) => basename(file)),
                ['.runConfig', 'Adobe Illustrator Prefs', 'MySets.kys'],
            );
        }),
    );

    suite.effect.each([
        { form: 'a chosen set whose file is missing', settings: CUSTOM_CHOSEN },
        { form: 'preferences choosing no set', settings: { 'Adobe Illustrator Prefs': '/plugin {}' } },
    ])('reads no tools from $form', ({ settings }) => Effect.map(readRows(settings), (rows) => assert.isEmpty(rows)));

    suite.effect.each([
        { form: 'an unknown modifier bit', modifiers: 225, code: 67 },
        { form: 'a control character', modifiers: 0, code: 1 },
        { form: 'the delete character', modifiers: 0, code: 127 },
    ])('refuses $form', ({ modifiers, code }) =>
        readRows({ ...CUSTOM_CHOSEN, 'MySets.kys': `/Tools { /Invalid { /Modifiers ${modifiers} /Key ${code} } }` }).pipe(
            Effect.flip,
            Effect.map((failed) => assert.instanceOf(failed, Schema.SchemaError)),
        ),
    );
});
