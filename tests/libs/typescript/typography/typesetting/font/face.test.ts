import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { sampleFont } from '@rasm/testing/sample-font';
import { FontLoader } from '@rasm/typesetting/font/loader';
import { Effect, Option, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const INTER = readFileSync(new URL(import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2')));
const GOOGLE_SANS_FLEX = readFileSync(new URL(import.meta.resolve('@fontsource-variable/google-sans-flex/files/google-sans-flex-latin-full-normal.woff2')));
const AXIS_VALUES = sampleFont({
    names: { 1: 'Axis Values', 2: 'Regular', 6: 'AxisValues-Regular', 256: 'Weight', 257: 'Italic', 260: 'Regular', 261: 'Bold', 262: 'Roman', 263: 'Bold Italic', 264: 'Light', 299: 'Normal' },
    tables: { STAT: [1, 1, 8, 2, 0, 20, 5, 0, 36, 299, 'wght', 256, 0, 'ital', 257, 1, 10, 22, 42, 58, 78, 1, 0, 2, 260, 400, 0, 2, 0, 0, 261, 700, 0, 650, 0, 750, 0, 3, 1, 2, 262, 0, 0, 1, 0, 4, 2, 0, 263, 0, 700, 0, 1, 1, 0, 1, 0, 1, 264, 300, 0] },
});
const opened = (data: Uint8Array) => FontLoader.use((loader) => loader.open(data));

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(FontLoader.layer, { excludeTestServices: true })('FontFace', (methods) => {
    methods.effect.prop(
        'maps any CSS font-weight onto the wght axis of Inter, clamped to its fvar range 100 to 900, and no other axis',
        { weight: Schema.Finite.check(Schema.isBetween({ minimum: 1, maximum: 1000 })) },
        Effect.fnUntraced(function* ({ weight }) {
            assert.deepStrictEqual((yield* opened(INTER)).coordinates({ weight }), { wght: weight < 100 ? 100 : Math.min(weight, 900) });
        }),
    );

    methods.effect.each([
        { settings: { weight: 700, width: 10, slope: { _tag: 'Oblique', angle: 12 }, size: 24 }, coordinates: { wght: 700, wdth: 25, slnt: -10, opsz: 24 } },
        { settings: { slope: { _tag: 'Oblique', angle: 6 }, size: 12 }, coordinates: { wght: 400, wdth: 100, slnt: -6, opsz: 12 } },
        { settings: { slope: { _tag: 'Italic' }, size: 12 }, coordinates: { wght: 400, wdth: 100, slnt: -10, opsz: 12 } },
        { settings: { size: 200 }, coordinates: { wght: 400, wdth: 100, slnt: 0, opsz: 144 } },
        { settings: { size: 12, opticalSizing: 'none' }, coordinates: { wght: 400, wdth: 100, slnt: 0 } },
        { settings: { weight: 700, size: 12, variations: { wght: 250, GRAD: 50 } }, coordinates: { wght: 250, wdth: 100, slnt: 0, opsz: 12 } },
    ] as const)(
        'resolves $settings to Google Sans Flex coordinates $coordinates',
        Effect.fnUntraced(function* ({ settings, coordinates }) {
            assert.deepStrictEqual((yield* opened(GOOGLE_SANS_FLEX)).coordinates(settings), coordinates);
        }),
    );

    methods.effect.each([
        { data: AXIS_VALUES, coordinates: { wght: 400, ital: 0 }, name: Option.some('Normal') },
        { data: AXIS_VALUES, coordinates: { wght: 700, ital: 0 }, name: Option.some('Bold') },
        { data: AXIS_VALUES, coordinates: { wght: 650, ital: 0 }, name: Option.some('Bold') },
        { data: AXIS_VALUES, coordinates: { wght: 649, ital: 0 }, name: Option.none() },
        { data: AXIS_VALUES, coordinates: { wght: 700, ital: 1 }, name: Option.some('Bold Italic') },
        { data: AXIS_VALUES, coordinates: { wght: 300, ital: 0 }, name: Option.none() },
        { data: INTER, coordinates: { wght: 100 }, name: Option.some('Thin') },
        { data: INTER, coordinates: { wght: 700 }, name: Option.some('Bold') },
    ])(
        'names $coordinates $name from its fvar named instances, then from STAT axis values with elidable ones left out, the elided fallback name, and older-sibling values ignored',
        Effect.fnUntraced(function* ({ data, coordinates, name }) {
            assert.deepStrictEqual((yield* opened(data)).instanceName(coordinates), name);
        }),
    );

    methods.effect.each([
        { cluster: 'A', covered: true },
        { cluster: 'e\u{0301}', covered: true },
        { cluster: 'A', presentation: 'emoji', covered: false },
        { cluster: '\u{0628}', covered: false },
    ] as const)(
        'answers $covered for Inter covering $cluster in presentation $presentation',
        Effect.fnUntraced(function* ({ cluster, covered, ...options }) {
            assert.strictEqual((yield* opened(INTER)).covers(cluster, 'presentation' in options ? options.presentation : undefined), covered);
        }),
    );

    methods.effect(
        'states a variable face as the ranges and unicode-range slices a font-face rule takes',
        Effect.fnUntraced(function* () {
            const probe = yield* opened(
                sampleFont({
                    glyphs: [
                        { name: 'A', unicode: 0x41, advance: 500, right: 400, top: 700 },
                        { name: 'B', unicode: 0x42, advance: 500, right: 400, top: 700 },
                        { name: 'D', unicode: 0x44, advance: 500, right: 400, top: 700 },
                        { name: 'one', unicode: 0x31, advance: 500, right: 400, top: 700 },
                        { name: 'beh', unicode: 0x06_28, advance: 500, right: 400, top: 700 },
                    ],
                }),
            );
            assert.deepStrictEqual((yield* opened(INTER)).descriptors(), { 'font-weight': '100 900', 'font-stretch': '100%', 'font-style': 'normal' });
            assert.sameDeepMembers(probe.slices(), [
                { script: 'Latn', unicodeRange: 'U+0041-0042, U+0044', codePoints: [0x41, 0x42, 0x44] },
                { script: 'Arab', unicodeRange: 'U+0628', codePoints: [0x06_28] },
                { script: 'Zyyy', unicodeRange: 'U+0031', codePoints: [0x31] },
            ]);
        }),
    );

    methods.effect(
        'solves the size-adjust at which a local face advances like this one, and the metric overrides that keep its line box',
        Effect.fnUntraced(function* () {
            const probe = yield* opened(sampleFont());
            const local = yield* opened(
                sampleFont({
                    family: 'FallbackProbe',
                    glyphs: [
                        { name: 'A', unicode: 0x41, advance: 300, right: 250, top: 700 },
                        { name: 'B', unicode: 0x42, advance: 450, right: 400, top: 700 },
                    ],
                }),
            );
            const { sizeAdjust, ascentOverride, descentOverride, lineGapOverride } = yield* probe.fallback(local, { language: 'en', text: 'AB' });
            const { ascender, descender, lineGap } = probe.metrics.horizontal;
            assert.deepStrictEqual({ sizeAdjust, ascentOverride, descentOverride, lineGapOverride }, { sizeAdjust: 1.6, ascentOverride: ascender / 1.6, descentOverride: -descender / 1.6, lineGapOverride: lineGap / 1.6 });
        }),
    );

    methods.effect(
        'refuses a fallback over text either face leaves unmapped, naming its characters',
        Effect.fnUntraced(function* () {
            const [inter, probe] = yield* Effect.all([opened(INTER), opened(sampleFont())]);
            const failure = yield* Effect.flip(inter.fallback(probe, { language: 'en', text: 'xyz' }));
            assert.deepStrictEqual(failure.reason, { _tag: 'Unmapped', characters: ['x', 'y', 'z'] });
        }),
    );
});
