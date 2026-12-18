import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { spaces } from 'colorjs.io/fn';
import { Array, Match, Option, Result } from 'effect';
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

// --- [TESTS] ---------------------------------------------------------------------------

describe(ColorScheme, () => {
    it.each(['light', 'dark'] as const)('reads as a %s scheme by default, its shadows deepening from ambient to key', (mode) => {
        const { canvas, foreground, shadow, shadowKey, shadowAmbient } = ColorScheme.default[mode];
        assert.strictEqual(ColorScheme.mode(canvas), mode);
        assert.isAtLeast(foreground.contrast(canvas), 7);
        assert.isAbove(Number(shadowAmbient.alpha), 0);
        assert.isAtMost(Number(shadowAmbient.alpha), Number(shadow.alpha));
        assert.isAtMost(Number(shadow.alpha), Number(shadowKey.alpha));
        assert.deepStrictEqual(ColorScheme.default.verify(), []);
    });

    it('finds text its background hides', () => {
        const { light } = ColorScheme.default;
        const hidden = ColorScheme.make({ ...ColorScheme.default, light: { ...light, foreground: light.canvas } });
        assert.deepInclude(hidden.verify(), { _tag: 'Contrast', mode: 'light', role: 'foreground', index: 0, backdrop: ['canvas'], algorithm: 'WCAG21', contrast: 1, minimum: 7 });
    });

    it('finds a ground that cannot be told from another', () => {
        const { light } = ColorScheme.default;
        const collapsed = ColorScheme.make({ ...ColorScheme.default, light: { ...light, surface: light.canvas } });
        assert.deepInclude(collapsed.verify(), { _tag: 'Distinction', mode: 'light', role: 'surface', backdrop: ['canvas'], distance: 0, minimum: Color.jnd });
    });

    it.each([
        { form: 'colors', surface: Color.of(spaces.OKLCH, [0.68, 0.18, 288]), accent: Color.of(spaces.OKLCH, [0.62, 0.17, 155]) },
        { form: 'CSS text', surface: 'oklch(0.68 0.18 288)', accent: 'oklch(0.62 0.17 155)' },
    ])('tints the grounds of a Tonal scheme by one hue and its accent by another, given as $form', ({ surface, accent }) => {
        const { light } = Result.getOrThrow(ColorScheme.derive({ seeds: { accent: surface }, variant: { _tag: 'Tonal', accent } }));
        assert.deepStrictEqual(deviations(light.canvas.to(spaces.OKLCH).coords.slice(2), [288], 5), []);
        assert.deepStrictEqual(deviations(light.accent.to(spaces.OKLCH).coords.slice(2), [155], 15), []);
    });

    it('drains a Monochrome scheme of chroma', () => {
        const { light } = Result.getOrThrow(ColorScheme.solve('light', { variant: { _tag: 'Monochrome' } }));
        assert.deepStrictEqual(deviations([...light.accent.to(spaces.OKLCH).coords.slice(1, 2), ...light.danger.to(spaces.OKLCH).coords.slice(1, 2)], [0, 0], 0.005), []);
    });

    it('holds muted text to the contrast of body text under High contrast', () => {
        const high = Result.getOrThrow(ColorScheme.solve('light', { contrast: { _tag: 'High' } }));
        assert.deepStrictEqual(
            [ColorScheme.default, high].map((scheme) => Option.getOrThrow(scheme.level('muted'))),
            [
                { WCAG21: 4.5, APCA: 60 },
                { WCAG21: 7, APCA: 75 },
            ],
        );
        assert.isAtLeast(high.light.muted.contrast(high.light.canvas), 7);
        assert.isAtLeast(Math.abs(high.light.muted.contrast(high.light.canvas, 'APCA')), 75);
    });

    it('lightens a middle gray canvas until text reads on it', () => {
        const options = { seeds: { light: Color.of(spaces.sRGB, [0.5, 0.5, 0.5]) } };
        assert.strictEqual(ColorScheme.derive(options).pipe(Result.flip, Result.getOrThrow).reason._tag, 'Unsolved');
        const { light } = Result.getOrThrow(ColorScheme.solve('light', options));
        assert.isAtLeast(light.foreground.contrast(light.canvas), 7);
    });

    it.each([
        { subject: 'variant', options: { variant: { _tag: 'Tonal', accent: 'not-a-color' } } },
        { subject: 'seeds', options: { seeds: { light: 'not-a-color' } } },
    ] as const)('refuses a $subject color that is not CSS', ({ subject, options }) => {
        const error = ColorScheme.derive(options).pipe(Result.flip, Result.getOrThrow);
        assert.deepStrictEqual([error.reason._tag, error.subject], ['Parse', subject]);
    });

    it.each([
        { property: '--color-canvas', role: 'canvas' },
        { property: '--color-foreground', role: 'foreground' },
        { property: '--color-shadow-key', role: 'shadowKey' },
        { property: '--color-shadow-ambient', role: 'shadowAmbient' },
    ] as const)('declares $property as the $role of both modes', ({ property, role }) => {
        const declared = emit({ declarations: 'inline' })
            .filter((node) => node.type === 'decl')
            .filter(({ prop }) => prop === property)
            .slice(0, 1)
            .flatMap(({ value }) => list.comma(value.replace(/^light-dark\((?<sides>.*)\)$/v, '$<sides>')))
            .map((css) => Result.getOrThrow(Color.parse(css)));
        const { light, dark } = ColorScheme.default;
        assert.deepStrictEqual(
            deviations(
                declared.map(({ alpha }) => alpha),
                [light[role].alpha, dark[role].alpha],
                1e-3,
            ),
            [],
        );
        assert.deepStrictEqual(
            deviations(
                Array.zipWith(declared, [light[role], dark[role]], (shown, solved) => shown.withAlpha(1).deltaE(solved.withAlpha(1), 'OK')),
                [0, 0],
                1e-3,
            ),
            [],
        );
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
        const blocks = emit({ selector, declarations: 'inline' }).flatMap(header);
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
        const { light, dark } = ColorScheme.default;
        const { groups } = ColorScheme.default.toPalette();
        assert.deepStrictEqual(
            groups.map((group) => [group.name, group.swatches[0]]),
            [
                ['light', { name: 'canvas', value: { _tag: 'Color', color: light.canvas }, kind: 'global' }],
                ['dark', { name: 'canvas', value: { _tag: 'Color', color: dark.canvas }, kind: 'global' }],
            ],
        );
        assert.includeMembers(
            groups.flatMap(({ swatches }) => swatches.map((swatch) => swatch.name)),
            ['accent-foreground', 'chart-1'],
        );
    });
});
