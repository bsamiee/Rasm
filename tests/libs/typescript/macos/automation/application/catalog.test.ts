import { assert, describe, it } from '@effect/vitest';
import { ApplicationEntry } from '@rasm/macos-automation/application/catalog';
import { Effect, Option, Record, Struct } from 'effect';

const form = (name: string, product: string, identifier: string, folder: string) =>
    ApplicationEntry.make({
        url: new URL(`file:///Applications/${encodeURIComponent(folder)}/${encodeURIComponent(name)}.app/`),
        executable: Option.none(),
        identifier,
        name,
        bundleName: Option.none(),
        version: Option.none(),
        build: Option.none(),
        scriptable: Option.none(),
        activationPolicy: 'regular',
        documentTypes: Option.none(),
        urlSchemes: Option.none(),
        multipleInstancesProhibited: Option.none(),
        quarantine: Option.none(),
        claim: Option.none(),
        appIntents: Option.none(),
        product,
        channel: Option.none(),
        drivenBy: Option.none(),
    });
const NAMED = {
    Illustrator: 'Adobe Illustrator 2027 (Beta)',
    'Adobe Illustrator': 'Adobe Illustrator 2027 (Beta)',
    'illustrator 2027': 'Adobe Illustrator 2027 (Beta)',
    ILST: 'Adobe Illustrator 2027 (Beta)',
    Photoshop: 'Adobe Photoshop (Beta)',
    'Adobe Illustrator 2027': 'Adobe Illustrator 2027',
    'com.adobe.illustrator': 'Adobe Illustrator 2027',
    'Adobe Illustrator 2027 (Beta)': 'Adobe Illustrator 2027 (Beta)',
} as const;
const CATALOG = [
    form('Adobe Acrobat', 'com.adobe.Acrobat.Pro', 'com.adobe.Acrobat.Pro', 'Adobe Acrobat DC'),
    form('Acrobat Distiller', 'com.adobe.distiller', 'com.adobe.distiller', 'Adobe Acrobat DC'),
    form('Adobe Illustrator 2027 (Beta)', 'ILST', 'com.adobe.illustratorBeta', 'Adobe Illustrator (Beta)'),
    form('Adobe Illustrator 2027', 'ILST', 'com.adobe.illustrator', 'Adobe Illustrator 2027'),
    form('Adobe Photoshop (Beta)', 'PHSP', 'com.adobe.Photoshop', 'Adobe Photoshop (Beta)'),
];
const LOOKUPS = Record.map(NAMED, (_, query) => ApplicationEntry.lookup(CATALOG, query, Effect.succeed([])));

describe('catalog', () => {
    it.effect('takes the first listed form of a product for a bare product name, and a later form only by its exact name or identifier', () =>
        Effect.gen(function* () {
            const found = yield* Effect.all(LOOKUPS);
            assert.deepStrictEqual(Record.map(found, Struct.get('name')), NAMED);
        }),
    );
    it.effect('refuses words two products share, naming each, and words no listed name holds', () =>
        Effect.gen(function* () {
            const [shared, none] = yield* Effect.all([ApplicationEntry.lookup(CATALOG, 'Acrobat', Effect.succeed([])).pipe(Effect.flip), ApplicationEntry.lookup(CATALOG, 'Lightroom', Effect.succeed([])).pipe(Effect.flip)]);
            assert.deepStrictEqual({ shared: shared.candidates, none: Option.getOrUndefined(none.query) }, { shared: ['Adobe Acrobat', 'Acrobat Distiller'], none: 'Lightroom' });
        }),
    );
});
