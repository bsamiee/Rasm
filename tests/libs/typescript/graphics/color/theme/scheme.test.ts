import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { spaces } from 'colorjs.io/fn';
import { Array, Match, Number, Option, Record, Result, Struct } from 'effect';
import { type ChildNode, list, parse } from 'postcss';
import { deviations } from '#/deviations';

// --- [OPERATIONS] ----------------------------------------------------------------------

const statements = (nodes: readonly ChildNode[]): readonly ChildNode[] => nodes.flatMap((node) => [node, ...('nodes' in node ? statements(node.nodes ?? []) : [])]);

const emit = (options?: Parameters<ColorScheme['toCss']>[0]) => ColorScheme.default.toCss(options).pipe(Result.getOrThrow, parse, ({ nodes }) => statements(nodes));
const header = Match.type<ChildNode>().pipe(
    Match.when({ type: 'rule' }, ({ selector }) => [selector]),
    Match.when({ type: 'atrule' }, ({ name, params }) => [`@${name} ${params}`]),
    Match.orElse(() => []),
);

// --- [FIXTURES] ------------------------------------------------------------------------

const inline = emit({ declarations: 'unregistered' }).filter((node) => node.type === 'decl');

// --- [TESTS] ---------------------------------------------------------------------------

describe(ColorScheme, () => {
    it.each(['light', 'dark'] as const)('reads as a %s scheme by default, its shadows deepening from ambient to key', (mode) => {
        const { canvas, 'neutral-text': ink, 'shadow-key': key, 'shadow-ambient': ambient } = Record.map(Struct.pick(ColorScheme.default.colors, ['canvas', 'neutral-text', 'shadow-key', 'shadow-ambient']), (pair) => pair[mode]);
        assert.strictEqual(ColorScheme.mode(canvas), mode);
        assert.isAtLeast(ink.contrast(canvas), 7);
        assert.isAbove(Number.Number(ambient.alpha), 0);
        assert.isAtMost(Number.Number(ambient.alpha), Number.Number(key.alpha));
        assert.deepStrictEqual(ColorScheme.default.verify(), []);
    });

    it.each(['light', 'dark'] as const)('solves every channel of a tone the caller names on its %s side', (mode) => {
        const { colors } = Result.getOrThrow(ColorScheme.derive({ tones: { brand: 'oklch(0.7 0.15 195)' } }));
        const label = colors['brand-on-fill'][mode];
        const fills = [colors['brand-fill'], colors['brand-fill-hover'], colors['brand-fill-pressed']].map((fill) => fill[mode]);
        const tinted = colors['brand-tint-pressed'][mode].compositeOver(colors.panel[mode]);
        assert.isAtLeast(Number.ReducerMin.combineAll(fills.map((fill) => label.contrast(fill))), 4.5);
        assert.isAtLeast(colors['brand-text'][mode].contrast(tinted), 4.5);
        assert.isAtLeast(Number.ReducerMin.combineAll([colors['brand-border'][mode].contrast(tinted), ...fills.map((fill) => fill.contrast(colors.canvas[mode]))]), 3);
        assert.isAtLeast(Number.ReducerMin.combineAll(Array.zipWith(fills, fills.slice(1), (rest, next) => rest.deltaE(next, 'OK'))), Color.jnd);
    });

    it('finds text its background hides', () => {
        const { colors } = ColorScheme.default;
        const hidden = ColorScheme.make({ ...ColorScheme.default, colors: { ...colors, 'neutral-text': { ...colors['neutral-text'], light: colors.canvas.light } } });
        assert.deepInclude(hidden.verify(), { _tag: 'Contrast', mode: 'light', token: 'neutral-text', backdrop: ['canvas'], algorithm: 'WCAG21', measured: 1, minimum: 7 });
    });

    it('finds a ground that cannot be told from another', () => {
        const { colors } = ColorScheme.default;
        const collapsed = ColorScheme.make({ ...ColorScheme.default, colors: { ...colors, surface: colors.canvas } });
        assert.deepInclude(collapsed.verify(), { _tag: 'Distinction', mode: 'light', token: 'surface', backdrop: ['canvas'], measured: 0, minimum: Color.jnd });
    });

    it.each([
        { form: 'colors', source: Color.of(spaces.OKLCH, [0.68, 0.18, 288]), accent: Color.of(spaces.OKLCH, [0.62, 0.17, 155]) },
        { form: 'CSS text', source: 'oklch(0.68 0.18 288)', accent: 'oklch(0.62 0.17 155)' },
    ])('tints the grounds of a Tonal scheme by its source and keeps its accent, given as $form', ({ source, accent }) => {
        const { colors } = Result.getOrThrow(ColorScheme.derive({ tones: { accent }, variant: { _tag: 'Tonal', source } }));
        assert.deepStrictEqual(deviations(colors.canvas.light.to(spaces.OKLCH).coords.slice(2), [288], 5), []);
        assert.deepStrictEqual(deviations(colors['accent-text'].light.to(spaces.OKLCH).coords.slice(2), [155], 15), []);
    });

    it('drains a Monochrome scheme of chroma', () => {
        const { colors, categorical } = Result.getOrThrow(ColorScheme.solve('light', { variant: { _tag: 'Monochrome' } }));
        const chroma = [colors['accent-text'], colors['danger-fill'], ...categorical].map(({ light }) => light.to(spaces.OKLCH).coords[1]);
        assert.deepStrictEqual(deviations(chroma, Array.replicate(0, chroma.length), 0.005), []);
    });

    it('holds muted text to the contrast of body text under High contrast', () => {
        const high = Result.getOrThrow(ColorScheme.solve('light', { contrast: { _tag: 'High' } }));
        const { muted, canvas } = Record.map(Struct.pick(high.colors, ['muted', 'canvas']), (pair) => pair.light);
        assert.deepStrictEqual(
            [ColorScheme.default, high].map((scheme) => Option.getOrThrow(scheme.level('muted'))),
            [
                { WCAG21: 4.5, APCA: 60 },
                { WCAG21: 7, APCA: 75 },
            ],
        );
        assert.isAtLeast(muted.contrast(canvas), 7);
        assert.isAtLeast(Math.abs(muted.contrast(canvas, 'APCA')), 75);
    });

    it('lightens a middle gray canvas until text reads on it', () => {
        const options = { canvas: { light: Color.of(spaces.sRGB, [0.5, 0.5, 0.5]) } };
        assert.strictEqual(ColorScheme.derive(options).pipe(Result.flip, Result.getOrThrow).reason._tag, 'Unsolved');
        const { colors } = Result.getOrThrow(ColorScheme.solve('light', options));
        assert.isAtLeast(colors['neutral-text'].light.contrast(colors.canvas.light), 7);
    });

    it.each<{ readonly input: string; readonly options: Parameters<typeof ColorScheme.derive<string>>[0] }>([
        { input: 'a source that is no color', options: { variant: { _tag: 'Tonal', source: 'not-a-color' } } },
        { input: 'a canvas that is no color', options: { canvas: { light: 'not-a-color' } } },
        { input: 'a tone under the name its canvases give', options: { tones: { neutral: '#808080' } } },
        { input: 'a tone no CSS property could spell', options: { tones: { 'Brand Color': '#808080' } } },
    ])('refuses $input', ({ options }) => {
        const error = ColorScheme.derive(options).pipe(Result.flip, Result.getOrThrow);
        assert.strictEqual(error.reason._tag, 'Parse');
    });

    it.each([
        { property: '--color-danger-text', pair: ColorScheme.default.colors['danger-text'] },
        { property: '--color-shadow-key', pair: ColorScheme.default.colors['shadow-key'] },
        { property: '--color-categorical-1', pair: Array.headNonEmpty(ColorScheme.default.categorical) },
    ])('declares $property for both modes', ({ property, pair }) => {
        const declaration = Array.findFirst(inline, ({ prop }) => prop === property).pipe(Option.getOrThrow);
        const declared = list.comma(declaration.value.replace(/^light-dark\((?<sides>.*)\)$/v, '$<sides>')).map((css) => Result.getOrThrow(Color.parse(css)));
        const expected = [pair.light, pair.dark];
        assert.lengthOf(declared, expected.length);
        Array.zipWith(declared, expected, (shown, solved) => {
            assert.deepStrictEqual(deviations([shown.alpha], [solved.alpha], 1e-3), []);
            assert.isBelow(shown.withAlpha(1).deltaE(solved.withAlpha(1), 'OK'), 1e-3);
        });
    });

    it('registers its properties ahead of the layer that declares them', () => {
        const blocks = emit({ layer: 'tokens' }).flatMap(header);
        assert.include(blocks, '@property --color-canvas');
        assert.deepStrictEqual(
            blocks.filter((block) => !block.startsWith('@property')),
            ['@layer tokens', ':root', '@media (color-gamut: p3)', ':root', '@media (prefers-contrast: more)', ':root', '@media (prefers-contrast: more) and (color-gamut: p3)', ':root'],
        );
    });

    it('declares inline under its selector alone, in every media query', () => {
        const selector = ':host, :host > [popover]';
        const blocks = emit({ selector, declarations: 'unregistered' }).flatMap(header);
        assert.deepStrictEqual(new Set(blocks.filter((block) => !block.startsWith('@media'))), new Set([selector]));
        assert.strictEqual(blocks.length, 7);
    });

    it.each([
        { subject: 'selector', options: { selector: ':root { color: red }' } },
        { subject: 'layer', options: { layer: 'tokens { a }' } },
    ])('refuses a $subject that opens a block of its own', ({ subject, options }) => {
        const error = ColorScheme.default.toCss(options).pipe(Result.flip, Result.getOrThrow);
        assert.deepStrictEqual([error.reason._tag, error.subject], ['Domain', subject]);
    });

    it('exports each mode as a group of global swatches', () => {
        const { canvas } = ColorScheme.default.colors;
        const { groups } = ColorScheme.default.toPalette();
        assert.deepStrictEqual(
            groups.map((group) => [group.name, group.swatches[0]]),
            [
                ['light', { name: 'canvas', value: { _tag: 'Color', color: canvas.light }, kind: 'global' }],
                ['dark', { name: 'canvas', value: { _tag: 'Color', color: canvas.dark }, kind: 'global' }],
            ],
        );
        assert.includeMembers(
            groups.flatMap(({ swatches }) => swatches.map((swatch) => swatch.name)),
            ['accent-on-fill', 'categorical-1'],
        );
    });
});
