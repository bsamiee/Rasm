import { assert, it } from '@effect/vitest';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog';
import { Installation } from '@rasm/macos-automation/application/installation';
import { Effect, HashSet, Option, Record, Struct } from 'effect';

const form = (name: string, product: string, identifier: string, folder: string) => ({
    ...Installation.make({
        url: new URL(`file:///Applications/${encodeURIComponent(folder)}/${encodeURIComponent(name)}.app/`),
        identifier,
        name,
        activationPolicy: 'regular',
    }),
    product,
    channel: Option.none<'release' | 'beta'>(),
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
const RELEASE_ILLUSTRATOR = form('Adobe Illustrator 2027', 'ILST', 'com.adobe.illustrator', 'Adobe Illustrator 2027');
const CATALOG = [
    form('Adobe Acrobat', 'com.adobe.Acrobat.Pro', 'com.adobe.Acrobat.Pro', 'Adobe Acrobat DC'),
    form('Acrobat Distiller', 'com.adobe.distiller', 'com.adobe.distiller', 'Adobe Acrobat DC'),
    form('Adobe Illustrator 2027 (Beta)', 'ILST', 'com.adobe.illustratorBeta', 'Adobe Illustrator (Beta)'),
    RELEASE_ILLUSTRATOR,
    form('Adobe Photoshop (Beta)', 'PHSP', 'com.adobe.Photoshop', 'Adobe Photoshop (Beta)'),
];
const LOOKUPS = Record.map(NAMED, (_, query) => ApplicationCatalog.lookup({ rows: CATALOG, query, further: Effect.succeed([]) }));

it.effect(
    'takes the first listed form of a product for a bare product name, and a later form only by its exact name or identifier',
    Effect.fnUntraced(function* () {
        const found = yield* Effect.all(LOOKUPS);
        assert.deepStrictEqual(Record.map(found, Struct.get('name')), NAMED);
    }),
);

it.effect(
    'refuses words two products share, naming each, and words no listed name holds',
    Effect.fnUntraced(function* () {
        const [shared, none] = yield* Effect.all([ApplicationCatalog.lookup({ rows: CATALOG, query: 'Acrobat', further: Effect.succeed([]) }).pipe(Effect.flip), ApplicationCatalog.lookup({ rows: CATALOG, query: 'Lightroom', further: Effect.succeed([]) }).pipe(Effect.flip)]);
        assert.deepStrictEqual({ shared: shared.candidates, none: Option.getOrUndefined(none.query) }, { shared: ['Adobe Acrobat', 'Acrobat Distiller'], none: 'Lightroom' });
    }),
);

it.effect(
    'prefers an attached bundle on its form name or identifier while keeping bare product names on the first listed form',
    Effect.fnUntraced(function* () {
        const archived = form('Adobe Acrobat', 'com.adobe.Acrobat.Pro', 'com.adobe.Acrobat.Pro', 'Archive');
        const rows = [...CATALOG, archived];
        const attached = HashSet.make(archived.url.href, RELEASE_ILLUSTRATOR.url.href);
        const [byForm, byProduct, byCode, fromFurther] = yield* Effect.all([
            ApplicationCatalog.lookup({ rows, query: 'Adobe Acrobat', further: Effect.succeed([]), prefer: attached }),
            ApplicationCatalog.lookup({ rows, query: 'Illustrator', further: Effect.succeed([]), prefer: attached }),
            ApplicationCatalog.lookup({ rows, query: 'ILST', further: Effect.succeed([]), prefer: attached }),
            ApplicationCatalog.lookup({ rows: CATALOG, query: 'Adobe Acrobat', further: Effect.succeed([archived]), prefer: attached }),
        ]);
        assert.deepStrictEqual([byForm.url.href, byProduct.name, byCode.name, fromFurther.url.href], [archived.url.href, 'Adobe Illustrator 2027 (Beta)', 'Adobe Illustrator 2027 (Beta)', archived.url.href]);
    }),
);
