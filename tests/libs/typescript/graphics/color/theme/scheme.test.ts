import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { AdaptiveColor } from '@rasm/color/theme/adaptive';
import { Palette } from '@rasm/color/theme/palette';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { spaces } from 'colorjs.io/fn';
import { Array, Match, Number, Option, Record, Result, Schema, Struct } from 'effect';
import { type ChildNode, list, parse } from 'postcss';
import { deviations } from '#/deviations';

// --- [OPERATIONS] ----------------------------------------------------------------------

const statements = (nodes: readonly ChildNode[]): readonly ChildNode[] => nodes.flatMap((node) => [node, ...('nodes' in node ? statements(node.nodes ?? []) : [])]);

const chromaOf = (color: Color) => color.to(spaces.OKLCH).coords[1] ?? 0;

const emit = (options?: Parameters<ColorScheme['toCss']>[0]) => ColorScheme.default.toCss(options).pipe(Result.getOrThrow, parse, ({ nodes }) => statements(nodes));
const header = Match.type<ChildNode>().pipe(
    Match.when({ type: 'rule' }, ({ selector }) => [selector]),
    Match.when({ type: 'atrule' }, ({ name, params }) => [`@${name} ${params}`]),
    Match.orElse(() => []),
);

// --- [FIXTURES] ------------------------------------------------------------------------

const unregistered = emit({ declarations: 'unregistered' }).filter((node) => node.type === 'decl');

// --- [TESTS] ---------------------------------------------------------------------------

describe(ColorScheme, () => {
    it.each(Struct.keys(AdaptiveColor.fields))('reads as a %s scheme by default, its overlays no more colorful than its canvas, its shadows deepening from ambient to key and its tints from disabled to pressed', (mode) => {
        const { colors } = ColorScheme.default;
        const shadows = (['shadow-ambient', 'shadow', 'shadow-key'] as const).map((token) => Number.Number(colors[token][mode].alpha));
        const tints = (['accent-tint-disabled', 'accent-tint', 'accent-tint-hover', 'accent-tint-pressed'] as const).map((token) => Number.Number(colors[token][mode].alpha));
        assert.strictEqual(ColorScheme.mode(colors.canvas[mode]), mode);
        assert.isAtMost(Number.max(chromaOf(colors.overlay[mode]), chromaOf(colors.elevated[mode])), chromaOf(colors.canvas[mode]));
        assert.isAbove(Math.min(...shadows, ...tints), 0);
        assert.deepStrictEqual(shadows, shadows.toSorted(Number.Order));
        assert.deepStrictEqual(tints, Array.dedupe(tints.toSorted(Number.Order)));
    });

    it.prop(
        'keeps each channel of a tone the caller names legible as an 8-bit display shows it, on every ground and tint it is read over',
        { hue: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 360 })), mode: Schema.Literals(Struct.keys(AdaptiveColor.fields)), contrast: ColorScheme.fields.contrast },
        ({ hue, mode, contrast }) => {
            const scheme = Result.getOrThrow(ColorScheme.derive({ tones: { brand: Color.of(spaces.OKLCH, [0.65, 0.16, hue]) }, contrast }));
            const tokens = scheme.tokens();
            const colorOf = (token: string) => Option.getOrThrow(Record.get(tokens, token))[mode];
            const grounds = Array.map(ColorScheme.Background.literals, colorOf);
            const surfaces = [...grounds, ...Array.cartesianWith(['neutral-tint-pressed', 'accent-tint-hover', 'brand-tint', 'brand-tint-pressed'], grounds, (tint, ground) => colorOf(tint).compositeOver(ground).quantize(spaces.sRGB))];
            const lowestContrast = (token: string, backdrops: readonly Color[]) => {
                const foreground = colorOf(token).quantize(spaces.sRGB);
                return Number.ReducerMin.combineAll(backdrops.map((backdrop) => foreground.contrast(backdrop)));
            };
            const fills = ['brand-fill', 'brand-fill-hover', 'brand-fill-pressed'].map(colorOf);
            assert.isAtLeast(Number.min(lowestContrast('brand-text', surfaces), lowestContrast('brand-on-fill', fills)), contrast._tag === 'High' ? 7 : 4.5);
            assert.isAtLeast(Number.min(lowestContrast('brand-border', surfaces), lowestContrast('brand-fill', grounds)), 3);
            assert.isAtLeast(lowestContrast('neutral-text', surfaces), 7);
            assert.deepStrictEqual(scheme.verify(), []);
        },
        { arbitrary: { runs: 12, seed: 11 } },
    );

    it.each([
        { theme: 'a light gray page', mode: 'light', canvas: '#f1f1f1', measures: [], minimumShare: 1 },
        { theme: 'a page near white', mode: 'light', canvas: '#f5f5f5', measures: ['OK'], minimumShare: 0.875 },
        { theme: 'Solarized Light', mode: 'light', canvas: '#fdf6e3', measures: ['OK'], minimumShare: 0.875 },
        { theme: 'Dracula', mode: 'dark', canvas: '#282a36', measures: [], minimumShare: 1 },
        { theme: 'Nord', mode: 'dark', canvas: '#2e3440', measures: [], minimumShare: 1 },
        { theme: 'pure white', mode: 'light', canvas: '#ffffff', measures: [], minimumShare: 1 },
    ] as const)('keeps the canvas of $theme, lifts overlays above it where light is left, tells every ground from the others and gives none a color of its own', ({ mode, canvas, measures, minimumShare }) => {
        const scheme = Result.getOrThrow(ColorScheme.derive({ canvas: { [mode]: canvas } }));
        const ground = scheme.colors.canvas[mode];
        assert.strictEqual(ground.toHex(), canvas);
        assert.strictEqual(scheme.colors.overlay[mode].luminance() > ground.luminance(), canvas !== '#ffffff');
        assert.isAtMost(Number.ReducerMax.combineAll(ColorScheme.Background.literals.map((name) => chromaOf(scheme.colors[name][mode]))), chromaOf(ground) + 0.002);
        const findings = scheme.verify();
        assert.deepStrictEqual<readonly string[]>(Array.dedupe(findings.map(({ measure }) => measure)), measures);
        assert.isAtLeast(Number.ReducerMin.combineAll([1, ...findings.map(({ required, reached }) => reached / required)]), minimumShare);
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
        assert.isAtLeast(muted.contrast(canvas), 7);
        assert.isAtLeast(Math.abs(muted.contrast(canvas, { algorithm: 'APCA' })), 75);
    });

    it('finds what an edited scheme misses, by its token, what lies under it and how far it falls short', () => {
        const { colors, ...scheme } = ColorScheme.default;
        const edited = ColorScheme.make({ ...scheme, colors: { ...colors, panel: colors.surface, muted: AdaptiveColor.of(colors.canvas.light, colors.muted.dark) } });
        const findingsOf = (name: string) =>
            edited
                .verify()
                .filter(({ mode }) => mode === 'light')
                .filter(({ token }) => token === name);
        assert.deepStrictEqual(findingsOf('panel'), [{ mode: 'light', token: 'panel', layers: ['surface'], measure: 'OK', required: 0.02, reached: 0 }]);
        assert.deepStrictEqual(
            findingsOf('muted').map(({ measure, required }) => [measure, required]),
            [['APCA', 60]],
        );
        assert.deepStrictEqual(new Set(edited.verify().map(({ token }) => token)), new Set(['surface', 'panel', 'muted']));
    });

    it('lightens a middle gray canvas until text reads on it', () => {
        const options = { canvas: { light: Color.of(spaces.sRGB, [0.5, 0.5, 0.5]) } };
        assert.match(ColorScheme.derive(options).pipe(Result.flip, Result.getOrThrow).message, /^light neutral-text on canvas: unsolved \(measure APCA, required 75, reached \d/v);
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
        const declaration = Array.findFirst(unregistered, ({ prop }) => prop === property).pipe(Option.getOrThrow);
        const declaredColors = list.comma(declaration.value.replace(/^light-dark\((?<sides>.*)\)$/v, '$<sides>')).map((css) => Result.getOrThrow(Color.parse(css)));
        const expected = [pair.light, pair.dark];
        assert.lengthOf(declaredColors, expected.length);
        Array.zipWith(declaredColors, expected, (declaredColor, schemeColor) => {
            assert.deepStrictEqual(deviations([declaredColor.alpha], [schemeColor.alpha], 1e-3), []);
            assert.isBelow(declaredColor.withAlpha(1).deltaE(schemeColor.withAlpha(1), 'OK'), 1e-3);
        });
    });

    it.prop(
        'keeps the hue of every series in each media query, so a chart reads alike under more contrast or a wider gamut',
        { hue: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 360 })) },
        ({ hue }) => {
            const css = ColorScheme.derive({ tones: { accent: Color.of(spaces.OKLCH, [0.61, 0.17, hue]) } }).pipe(
                Result.andThen((scheme) => scheme.toCss({ declarations: 'unregistered' })),
                Result.getOrThrow,
                parse,
            );
            const series = Map.groupBy(
                statements(css.nodes).filter((node) => node.type === 'decl' && node.prop.startsWith('--color-categorical-')),
                (node) => (node.type === 'decl' ? node.prop : ''),
            );
            const turns = [...series.values()].flatMap((nodes) => {
                const hues = nodes.flatMap((node) => (node.type === 'decl' ? [...node.value.matchAll(/oklch\([^\)]+\)/gv)].map(([color]) => Number.Number(Result.getOrThrow(Color.parse(color)).coords[2])) : []));
                return hues.map((turn) => Math.abs(((turn - (hues[0] ?? 0) + 540) % 360) - 180));
            });
            assert.strictEqual(series.size, 8);
            assert.isTrue(turns.every((turn) => turn < 20));
        },
        { arbitrary: { runs: 8, seed: 3 } },
    );

    it('registers its properties ahead of the layer that declares them', () => {
        const blocks = emit({ layer: 'tokens' }).flatMap(header);
        assert.include(blocks, '@property --color-canvas');
        assert.deepStrictEqual(
            blocks.filter((block) => !block.startsWith('@property')),
            ['@layer tokens', ':root', '@media (color-gamut: p3)', ':root', '@media (prefers-contrast: more)', ':root', '@media (prefers-contrast: more) and (color-gamut: p3)', ':root'],
        );
    });

    it('declares unregistered properties under its selector alone, in every media query', () => {
        const selector = ':host, :host > [popover]';
        const blocks = emit({ selector, declarations: 'unregistered' }).flatMap(header);
        assert.deepStrictEqual(new Set(blocks.filter((block) => !block.startsWith('@media'))), new Set([selector]));
        assert.strictEqual(blocks.length, 7);
    });

    it.each([
        { subject: 'selector', options: { selector: ':root { color: red }' } },
        { subject: 'layer', options: { layer: 'tokens { a }' } },
        { subject: 'layer', options: { layer: 'a b' } },
        { subject: 'layer', options: { layer: '1x' } },
        { subject: 'selector', options: { selector: ':root;' } },
    ])('refuses a $subject of $options, which CSS would drop with every color in it', ({ subject, options }) => {
        const error = ColorScheme.default.toCss(options).pipe(Result.flip, Result.getOrThrow);
        assert.deepStrictEqual([error.reason._tag, error.subject], ['Domain', subject]);
    });

    it('exports each mode as a group of global swatches', () => {
        const { canvas } = ColorScheme.default.colors;
        const { groups } = Palette.fromScheme(ColorScheme.default);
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
