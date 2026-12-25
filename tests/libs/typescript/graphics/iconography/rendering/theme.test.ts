import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { AdaptiveColor } from '@rasm/color/theme/adaptive';
import { IconTheme } from '@rasm/iconography/rendering/theme';
import { Effect, Match, Option, Record, Schema, SchemaIssue } from 'effect';
import { type ChildNode, parse } from 'postcss';

// --- [OPERATIONS] ----------------------------------------------------------------------

const declarations = (nodes: readonly ChildNode[], scope = ''): readonly string[] =>
    nodes.flatMap(
        Match.type<ChildNode>().pipe(
            Match.when({ type: 'decl' }, ({ prop, value }): readonly string[] => [`${scope}${prop}: ${value}`]),
            Match.when({ type: 'rule' }, ({ selector, nodes: children }) => declarations(children, `${scope}${selector} `)),
            Match.when({ type: 'atrule' }, ({ name, params, nodes: children = [] }) => declarations(children, `@${name} ${params} `)),
            Match.orElse(() => []),
        ),
    );

// --- [FIXTURES] ------------------------------------------------------------------------

const WHITE = AdaptiveColor.of(Color.white);
const BLACK = AdaptiveColor.of(Color.black);
const INVERTED = AdaptiveColor.of(Color.black, Color.white);
const Channel = Schema.Literals(['none', '20%', '100%']);
const THEME = Schema.decodeSync(IconTheme)({ color: '#888888', parts: { accent: { fill: '#2266cc', stroke: '#003388', opacity: 0.5, fillOpacity: 0.5, strokeOpacity: 0.8 }, shared: { color: '#334455', opacity: 0.5 } } });

// --- [TESTS] ---------------------------------------------------------------------------

describe(IconTheme, () => {
    it.each([
        { role: 'fill', part: 'accent', color: '#2266cc40' },
        { role: 'stroke', part: 'accent', color: '#00338866' },
        { role: 'stroke', part: 'shared', color: '#33445580' },
        { role: 'fill', part: 'unstyled', color: '#888888' },
    ] as const)('colors the $role of part $part $color', ({ role, part, color }) => {
        assert.strictEqual(THEME.colorOf(role, part).light.toHex(), color);
    });

    it('finds each paint too faint on a backdrop, as its opacity composites it', () => {
        const theme = IconTheme.of(Color.of(Color.gamuts.sRGB.space, [0x77 / 255, 0x77 / 255, 0x77 / 255]), { accent: { fill: BLACK, opacity: 0.5 } });
        assert.deepStrictEqual(
            theme.verify([BLACK, WHITE], { WCAG21: 4.5 }).map(({ part, property, backdrop, contrast }) => ({ part, property, backdrop, contrast: contrast.toFixed(2) })),
            [
                { part: Option.none(), property: 'color', backdrop: 1, contrast: '4.48' },
                { part: Option.some('accent'), property: 'fill', backdrop: 0, contrast: '1.00' },
                { part: Option.some('accent'), property: 'fill', backdrop: 1, contrast: '3.98' },
            ],
        );
    });

    it('measures a paint by every algorithm of the level', () => {
        assert.deepStrictEqual(
            IconTheme.of(THEME.color)
                .verify([WHITE], { WCAG21: 4.5, APCA: 75 })
                .map(({ algorithm, contrast, minimum }) => ({ algorithm, contrast: contrast.toFixed(2), minimum })),
            [
                { algorithm: 'WCAG21', contrast: '3.54', minimum: 4.5 },
                { algorithm: 'APCA', contrast: '63.06', minimum: 75 },
            ],
        );
    });

    it('declares the paints and opacities of one theme under its part classes', () => {
        assert.deepStrictEqual(declarations(parse(THEME.toCss()).nodes), [
            'svg color: rgba(136, 136, 136)',
            '.accent fill: rgba(34, 102, 204)',
            '.accent stroke: rgba(0, 51, 136)',
            '.accent opacity: 0.5',
            '.accent fill-opacity: 0.5',
            '.accent stroke-opacity: 0.8',
            '.shared color: rgba(51, 68, 85)',
            '.shared opacity: 0.5',
        ]);
    });

    it.each([
        { output: 'no mode, as pairs beside the paints both modes share', mode: undefined, declared: ['svg:root color-scheme: light dark', 'svg color: light-dark(rgba(0, 0, 0), rgba(255, 255, 255))', '.steady fill: rgba(255, 255, 255)'] },
        { output: 'the dark mode alone', mode: 'dark', declared: ['svg color: rgba(255, 255, 255)', '.steady fill: rgba(255, 255, 255)'] },
    ] as const)('declares an adaptive theme for $output', ({ mode, declared }) => {
        assert.deepStrictEqual(declarations(parse(IconTheme.of(INVERTED, { steady: { fill: WHITE } }).toCss(mode)).nodes), declared);
    });

    it('finds a paint too faint in the one mode where it is', () => {
        assert.deepStrictEqual(
            IconTheme.of(INVERTED)
                .verify([WHITE], { WCAG21: 4.5 })
                .map(({ mode, contrast }) => ({ mode, contrast })),
            [{ mode: 'dark', contrast: 1 }],
        );
    });

    it.each([
        { input: 'one color', value: '#0af', color: { light: '#0af', dark: '#0af' } },
        { input: 'a color per mode', value: { light: '#0af', dark: '#fff' }, color: { light: '#0af', dark: '#fff' } },
        { input: 'a whole theme', value: { color: '#0af', parts: {} }, color: { light: '#0af', dark: '#0af' } },
    ])('reads a theme from $input', ({ value, color }) => {
        assert.deepStrictEqual(Schema.decodeSync(IconTheme.Input)(value), Schema.decodeSync(IconTheme)({ color }));
    });

    it('restates paints beyond sRGB for P3 displays after an sRGB fallback', () => {
        const theme = IconTheme.of(INVERTED, { accent: { fill: AdaptiveColor.of(Color.of(Color.gamuts.P3.space, [1, 0, 0]), Color.of(Color.gamuts.P3.space, [0, 1, 0])) } });
        const [fallback, ...wide] = declarations(parse(theme.toCss()).nodes).slice(2);
        assert.match(String(fallback), /^\.accent fill: light-dark\(rgba\([^\)]+\), rgba\([^\)]+\)\)$/v);
        assert.deepStrictEqual(wide, ['@media (color-gamut:p3) .accent fill: light-dark(color(display-p3 1 0 0), color(display-p3 0 1 0))']);
    });

    it.prop('draws each missing component of a color as zero', { red: Channel, green: Channel, blue: Channel, alpha: Channel }, (components) => {
        const drawn = ({ red, green, blue, alpha }: Readonly<Record<keyof typeof components, string>>) => Schema.decodeSync(IconTheme.Input)(`rgb(${red} ${green} ${blue} / ${alpha})`).toCss();
        assert.strictEqual(drawn(components), drawn(Record.map(components, (component) => component.replace('none', '0%'))));
    });

    it.effect.each([
        { fault: 'a part name no class selector reads', parts: { '1invalid': { fill: '#fff' } }, issues: [{ path: ['parts', '1invalid'], message: 'Expected a name an unescaped ASCII class selector reads' }] },
        { fault: 'a part name of two words', parts: { 'a b': { fill: '#fff' } }, issues: [{ path: ['parts', 'a b'], message: 'Expected a name an unescaped ASCII class selector reads' }] },
        { fault: 'a part that paints nothing', parts: { accent: {} }, issues: [{ path: ['parts', 'accent'], message: 'Expected a value with at least 1 entry' }] },
    ])(
        'names $fault',
        Effect.fnUntraced(function* ({ parts, issues }) {
            const refused = yield* Effect.flip(Schema.decodeEffect(IconTheme)({ color: '#000', parts }));
            assert.deepStrictEqual(SchemaIssue.makeFormatterStandardSchemaV1()(refused.issue).issues, issues);
        }),
    );
});
