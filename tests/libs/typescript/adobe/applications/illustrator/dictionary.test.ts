import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import { readIllustratorPreferences } from '@rasm/illustrator/preferences.node';
import { Effect, Schema, Struct } from 'effect';
import { fakeInstallation } from '#/fake-installation';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readDictionary = Effect.fnUntraced(function* (source: string) {
    const { application, library } = yield* fakeInstallation({ 'Adobe Illustrator Prefs': source });
    return (yield* readIllustratorPreferences(application, Schema.Unknown).pipe(Effect.provide(AdobeInstallation.layer({ library })))).map(Struct.get('preferences'));
});

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer)('Illustrator preference dictionary', (suite) => {
    suite.effect.each([
        { form: 'words and strings', source: String.raw`/Rulers 1.5 /Kind () /label (left\) right\\end)`, expected: { Rulers: '1.5', Kind: '', label: String.raw`left) right\end` } },
        { form: 'a byte string over several lines in brackets', source: '/FileName [ 6\r\n\t4d79\r\n\t53657473\r\n]\r\n', expected: { FileName: '4d7953657473' } },
        { form: 'a byte string in angle brackets', source: '/FileName < 6 4D 79 53 65 74 73 >', expected: { FileName: '4D7953657473' } },
        { form: 'a dictionary after a nested one', source: '/plugin { /empty {} /Sets { /IsPreset 0 } } /Menus {}', expected: { plugin: { empty: {}, Sets: { IsPreset: '0' } }, Menus: {} } },
        { form: 'the names without values each shortcut set ends in', source: '/Tools {}\n/type {\n\t/raw \n\t/string \n\t/directory \n}\n', expected: { Tools: {}, type: { raw: '', string: '', directory: '' } } },
        { form: 'escaped spaces, and Korean in octal bytes past 377', source: String.raw`/Adobe\ CSXS\ angular\753\635\674\754\635\664\753\670\614\753\637\654\753\646\654 1`, expected: { 'Adobe CSXS angular라이브러리': '1' } },
        { form: 'an escaped backslash before digits', source: String.raw`/path (C:\\101\\Swatches)`, expected: { path: String.raw`C:\101\Swatches` } },
    ])('reads $form', ({ source, expected }) => Effect.map(readDictionary(source), (read) => assert.deepStrictEqual(read, [expected])));

    suite.effect.each([
        { form: 'a bare word where a name belongs', source: 'unkeyed /plugin {}' },
        { form: 'a nested name the file ends after', source: '/plugin {} /outer { /orphan' },
        { form: 'a dictionary the file ends inside', source: '/plugin { /ignored 3' },
        { form: 'an unmatched closing brace', source: '/plugin {} } /ignored 2' },
        { form: 'an unterminated string', source: '/plugin {} /label (draft' },
        { form: 'a byte string of other characters', source: '/FileName [ 6 no hex ]' },
    ])('refuses $form', ({ source }) =>
        readDictionary(source).pipe(
            Effect.flip,
            Effect.map((failed) => assert.instanceOf(failed, Schema.SchemaError)),
        ),
    );
});
