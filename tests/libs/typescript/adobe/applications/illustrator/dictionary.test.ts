import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { PreferencesFolder } from '@rasm/adobe-installation/preferences-folder';
import { readPreferences } from '@rasm/illustrator/preferences.node';
import { Effect, Schema, Struct } from 'effect';
import { installIllustrator } from '#/install-illustrator';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readPlugins = Effect.fnUntraced(function* (source: string) {
    const { product, preferences } = yield* installIllustrator({ 'Adobe Illustrator Prefs': source });
    return (yield* readPreferences(product).pipe(Effect.provideService(PreferencesFolder, preferences))).map(Struct.get('plugin'));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(layer)('Illustrator preference dictionary', (suite) => {
    suite.effect.each([
        { form: 'a slash name and a bare word', source: '/plugin { /KBSCShortcutFile { /IsPreset /0 /FileName 4d7953657473 } }' },
        { form: 'escaped names and a parenthesized string', source: String.raw`/plugin { /KBSCShortcutFile { /Is\Preset 0 /File\Name (4d7953\657473) } }` },
        { form: 'a length-prefixed bracket byte string', source: '/plugin { /KBSCShortcutFile { /IsPreset 0 /FileName [ 6 4d 79\n53 65 74 73 ] } }' },
        { form: 'a length-prefixed angle byte string', source: '/plugin { /KBSCShortcutFile { /IsPreset 0 /FileName < 6 4D 79 53 65 74 73 > } }' },
        { form: 'a sibling after a nested dictionary of escaped delimiters', source: String.raw`/ignored { /space\ name /slash\/name /label (left\) right\\end) /empty {} } /plugin { /KBSCShortcutFile { /IsPreset 0 /FileName [ 6 4d7953657473 ] } }` },
    ])('reads $form', ({ source }) => Effect.map(readPlugins(source), (plugins) => assert.deepStrictEqual(plugins, [{ KBSCShortcutFile: { IsPreset: false, FileName: 'MySets' } }])));

    suite.effect.each([
        { form: 'a bare word where a name belongs', source: 'unkeyed /plugin {}' },
        { form: 'a name without its value', source: '/plugin {} /orphan' },
        { form: 'a nested name without its value', source: '/plugin {} /outer { /orphan' },
        { form: 'a closing brace in place of a value', source: '/plugin { /orphan }' },
        { form: 'a dictionary the file ends inside', source: '/plugin { /ignored 3' },
        { form: 'an unmatched closing brace', source: '/plugin {} } /ignored 2' },
        { form: 'an unterminated string', source: '/plugin {} /label (draft' },
    ])('refuses $form', ({ source }) =>
        readPlugins(source).pipe(
            Effect.flip,
            Effect.map((failed) => assert.instanceOf(failed, Schema.SchemaError)),
        ),
    );
});
