import { assert, describe, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { readPreferences } from '@rasm/illustrator/preferences.node';
import { Effect, Result, Schema } from 'effect';
import { Fixture } from '#/installed-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const parsePreferences = Effect.fnUntraced(function* (source: string) {
    const { product, preferences } = yield* Fixture.layout({ [`${Fixture.settings}/.runConfig`]: Fixture.ran, [`${Fixture.settings}/Adobe Illustrator Prefs`]: source });
    const rows = yield* readPreferences(product).pipe(Fixture.withPreferences(preferences));
    return rows.map(({ plugin }) => plugin);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Illustrator preference dictionary grammar', () => {
    it.effect.each([
        { form: 'a slash name and a bare word', source: '/plugin { /KBSCShortcutFile { /IsPreset /0 /FileName 4d7953657473 } }' },
        { form: 'escaped names and a parenthesized string', source: String.raw`/plugin { /KBSCShortcutFile { /Is\Preset 0 /File\Name (4d7953\657473) } }` },
        { form: 'a length-prefixed bracket byte string', source: '/plugin { /KBSCShortcutFile { /IsPreset 0 /FileName [ 6 4d 79\n53 65 74 73 ] } }' },
        { form: 'a length-prefixed angle byte string', source: '/plugin { /KBSCShortcutFile { /IsPreset 0 /FileName < 6 4D 79 53 65 74 73 > } }' },
        { form: 'a nested dictionary followed by a sibling after escaped delimiters', source: String.raw`/ignored { /space\ name /slash\/name /label (left\) right\\end) /empty {} } /plugin { /KBSCShortcutFile { /IsPreset 0 /FileName [ 6 4d7953657473 ] } }` },
    ])('decodes $form at the preference boundary', ({ source }) => Effect.map(parsePreferences(source), (decoded) => assert.deepStrictEqual(decoded, [{ KBSCShortcutFile: { IsPreset: false, FileName: 'MySets' } }])));

    it.effect.each([
        { form: 'a bare word where a name belongs', source: 'unkeyed /plugin {}' },
        { form: 'a name without its value', source: '/plugin {} /orphan' },
        { form: 'a nested name without its value', source: '/plugin {} /outer { /orphan' },
        { form: 'a closing brace in place of a value', source: '/plugin { /orphan }' },
        { form: 'an unclosed dictionary at EOF', source: '/plugin { /ignored 3' },
        { form: 'an unmatched closing brace', source: '/plugin {} } /ignored 2' },
        { form: 'an unterminated text value', source: '/plugin {} /label (draft' },
    ])(
        'rejects $form: $source',
        Effect.fnUntraced(function* ({ source }) {
            const result = yield* Effect.result(parsePreferences(source));
            assertTrue(Result.isFailure(result), `Malformed dictionary accepted: ${source}`);
            assert.instanceOf(result.failure, Schema.SchemaError);
            assert.include(result.failure.message, 'Illustrator dictionary');
        }),
    );
});
