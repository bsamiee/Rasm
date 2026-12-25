import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { sampleFont } from '@rasm/testing/sample-font';
import { Fonts } from '@rasm/typesetting/fonts';
import { Array, Effect, Option } from 'effect';
import { woff2Decode } from 'woff-lib/decode';

// --- [FIXTURES] ------------------------------------------------------------------------

const INTER = readFileSync(new URL(import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2')));
const GOOGLE_SANS_FLEX = readFileSync(new URL(import.meta.resolve('@fontsource-variable/google-sans-flex/files/google-sans-flex-latin-full-normal.woff2')));
const opened = (data: Uint8Array, selection?: Parameters<Fonts['Service']['open']>[1]) => Fonts.use((fonts) => fonts.open(data, selection));

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(Fonts.layer, { excludeTestServices: true })('Fonts.open', (methods) => {
    methods.effect.each([
        { label: 'installable', fsType: 0x00_00, expected: { permission: 'installable', subsetting: true, outlines: true } },
        { label: 'editable + no subsetting', fsType: 0x01_08, expected: { permission: 'editable', subsetting: false, outlines: true } },
        { label: 'preview + bitmap only', fsType: 0x02_04, expected: { permission: 'preview', subsetting: true, outlines: false } },
        { label: 'restricted', fsType: 0x00_02, expected: { permission: 'restricted', subsetting: true, outlines: true } },
    ] as const)(
        'decodes OS/2 fsType flags and typo metrics for $label',
        Effect.fnUntraced(function* ({ fsType, expected }) {
            const face = yield* opened(sampleFont({ tables: { 'OS/2': Array.makeBy(39, (at) => ({ 4: fsType, 34: 760, 35: -240 })[at] ?? 0) } }));
            assert.deepStrictEqual({ embedding: face.embedding, typo: face.metrics.typo }, { embedding: Option.some(expected), typo: Option.some({ ascender: 0.76, descender: -0.24 }) });
        }),
    );

    methods.effect(
        'reads STAT axis values of formats 1 to 4 with their names, order, and flags, and the elided fallback name',
        Effect.fnUntraced(function* () {
            const { styles } = yield* opened(
                sampleFont({
                    names: { 1: 'TablesProbe', 2: 'Regular', 6: 'TablesProbe-Regular', 256: 'Weight', 257: 'Italic', 260: 'Regular', 261: 'Bold', 262: 'Roman', 263: 'Bold Italic', 264: 'Light', 299: 'Fallback' },
                    tables: { STAT: [1, 1, 8, 2, 0, 20, 5, 0, 36, 299, 'wght', 256, 0, 'ital', 257, 1, 10, 22, 42, 58, 78, 1, 0, 2, 260, 400, 0, 2, 0, 0, 261, 700, 0, 650, 0, 750, 0, 3, 1, 2, 262, 0, 0, 1, 0, 4, 2, 0, 263, 0, 700, 0, 1, 1, 0, 1, 0, 1, 264, 300, 0] },
                }),
            );
            const point = (value: number, linked = Option.none<number>()) => ({ min: value, nominal: value, max: value, linked });
            assert.deepStrictEqual(
                { fallback: styles.fallback, values: styles.values },
                {
                    fallback: Option.some('Fallback'),
                    values: [
                        { name: 'Regular', axes: { wght: point(400) }, ordering: 0, elidable: true, olderSibling: false },
                        { name: 'Bold', axes: { wght: { min: 650, nominal: 700, max: 750, linked: Option.none() } }, ordering: 0, elidable: false, olderSibling: false },
                        { name: 'Roman', axes: { ital: point(0, Option.some(1)) }, ordering: 1, elidable: true, olderSibling: false },
                        { name: 'Bold Italic', axes: { wght: point(700), ital: point(1) }, ordering: 0, elidable: false, olderSibling: false },
                        { name: 'Light', axes: { wght: point(300) }, ordering: 0, elidable: false, olderSibling: true },
                    ],
                },
            );
        }),
    );

    methods.effect(
        'lists the design and supported languages of the meta table',
        Effect.fnUntraced(function* () {
            const { languages } = yield* opened(sampleFont({ tables: { meta: [0, 1, 0, 0, 0, 40, 0, 2, 'dlng', 0, 40, 0, 6, 'slng', 0, 46, 0, 10, 'en, fa', 'Latn, Arab'] } }));
            assert.deepStrictEqual(languages, { design: ['en', 'fa'], supported: ['Latn', 'Arab'] });
        }),
    );

    methods.effect(
        'decodes a Macintosh Japanese name record as Shift_JIS',
        Effect.fnUntraced(function* () {
            const { fullName } = yield* opened(sampleFont({ tables: { name: [0, 1, 18, 1, 1, 11, 4, 2, 0, Uint8Array.of(0x82, 0xa0)] } }));
            assert.deepStrictEqual(fullName, Option.some('あ'));
        }),
    );

    methods.effect(
        'shortens a generated PostScript name past 127 characters to a hash ending in three periods (Adobe TN#5902)',
        Effect.fnUntraced(function* () {
            const long = sampleFont({ source: yield* Effect.promise(() => woff2Decode(INTER)), names: { 1: 'InterLong', 2: 'Regular', 6: 'InterLong-Regular', 25: 'A'.repeat(120) } });
            const name = Option.getOrThrow((yield* opened(long, { variations: { wght: 512.25 } })).postscriptName);
            assert.deepStrictEqual({ length: name.length, ending: name.slice(-3) }, { length: 127, ending: '...' });
        }),
    );

    methods.effect(
        'names a face at coordinates by its axis values and opens the same coordinates again from that name',
        Effect.fnUntraced(function* () {
            const placed = yield* opened(INTER, { variations: { wght: 412.25 } });
            const reopened = yield* opened(INTER, { postscriptName: Option.getOrThrow(placed.postscriptName) });
            assert.isTrue(Option.exists(placed.postscriptName, (name) => name.endsWith('_412.25wght')));
            assert.deepStrictEqual([placed.weight, reopened.weight], [412.25, 412.25]);
        }),
    );

    methods.effect(
        'holds a face opened as a named instance at the weight of that instance under a style of another weight',
        Effect.fnUntraced(function* () {
            const bold = yield* opened(INTER, { postscriptName: 'Inter-Bold' });
            const inter = yield* opened(INTER);
            assert.deepStrictEqual(bold.coordinates({ weight: 400 }), { wght: 700 });
            assert.strictEqual(bold.at({ weight: 400 }).shape('Hamburg').advance(), inter.at({ weight: 700 }).shape('Hamburg').advance());
        }),
    );

    methods.effect(
        'leaves the optical size of a face opened by name to the size it is set at, and pins it once a size is stated',
        Effect.fnUntraced(function* () {
            const { postscriptName } = yield* Effect.fromOption(Array.findFirst((yield* opened(GOOGLE_SANS_FLEX)).namedInstances, ({ variations }) => variations['wght'] === 700));
            const selection = { postscriptName: Option.getOrThrow(postscriptName) };
            const [named, sized] = yield* Effect.all([opened(GOOGLE_SANS_FLEX, selection), opened(GOOGLE_SANS_FLEX, { ...selection, size: 12 })]);
            assert.deepInclude(named.coordinates({ size: 60 }), { wght: 700, opsz: 60 });
            assert.deepInclude(sized.coordinates({ size: 60 }), { wght: 700, opsz: 12 });
        }),
    );

    methods.effect(
        'answers equal bytes and selections with one face',
        Effect.fnUntraced(function* () {
            const [first, second, placed] = yield* Effect.all([opened(INTER), opened(Uint8Array.from(INTER)), opened(INTER, { variations: { wght: 300 } })]);
            assert.strictEqual(first, second);
            assert.notStrictEqual<unknown>(first, placed);
        }),
    );

    methods.effect.each([
        { refused: 'bytes of no font', data: Uint8Array.of(1, 2, 3, 4), selection: {}, tag: 'Unreadable' },
        { refused: 'a STAT table ending inside its header', data: sampleFont({ tables: { STAT: [1, 1, 8] } }), selection: {}, tag: 'Unreadable' },
        { refused: 'an instance the font lacks', data: INTER, selection: { postscriptName: 'NoSuchInstance-Bold' }, tag: 'SearchError' },
    ] as const)(
        'refuses $refused as $tag',
        Effect.fnUntraced(function* ({ data, selection, tag }) {
            const failure = yield* Effect.flip(opened(data, selection));
            assert.strictEqual(failure._tag === 'TypesettingError' ? failure.reason._tag : failure._tag, tag);
        }),
    );

    methods.effect(
        'names a face opened as Inter-Bold and moved to weight 400 by where it stands',
        Effect.fnUntraced(function* () {
            const [regular, moved] = yield* Effect.all([opened(INTER), opened(INTER, { postscriptName: 'Inter-Bold', variations: { wght: 400 } })]);
            assert.deepStrictEqual([moved.weight, moved.postscriptName, moved.style], [400, regular.postscriptName, regular.style]);
        }),
    );

    methods.effect(
        'sets a face without settings at the coordinates it was opened with, and reads its design units as em',
        Effect.fnUntraced(function* () {
            const [resting, moved] = yield* Effect.all([opened(GOOGLE_SANS_FLEX), opened(GOOGLE_SANS_FLEX, { variations: { wdth: 60 } })]);
            const advances = [resting, moved].map((face) => face.at().shape('Hamburg').advance());
            assert.deepStrictEqual(advances, [resting.at({ opticalSizing: 'none' }).shape('Hamburg').advance(), resting.at({ opticalSizing: 'none', width: 60 }).shape('Hamburg').advance()]);
            assert.strictEqual(resting.em(resting.unitsPerEm / 4), 0.25);
        }),
    );
});
