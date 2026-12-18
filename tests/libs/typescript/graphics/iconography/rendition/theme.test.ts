import { assert, describe, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Color } from '@rasm/color/color';
import { Theme } from '@rasm/iconography/rendition/theme';
import { Effect, Match, Option, Schema } from 'effect';
import { type ChildNode, parse } from 'postcss';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WHITE = Color.of(Color.gamuts.sRGB.space, [1, 1, 1]);
const BLACK = Color.of(Color.gamuts.sRGB.space, [0, 0, 0]);
const BLUE = Color.of(Color.gamuts.sRGB.space, [0.2, 0.4, 0.8]);
const THEME = Schema.decodeSync(Theme)({ color: '#888888', parts: { accent: { fill: '#2266cc', stroke: '#003388', opacity: 0.5, fillOpacity: 0.5, strokeOpacity: 0.8 }, shared: { color: '#334455', opacity: 0.5 } } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const declarations = (nodes: readonly ChildNode[], scope = ''): readonly string[] =>
    nodes.flatMap(
        Match.type<ChildNode>().pipe(
            Match.when({ type: 'decl' }, ({ prop, value }): readonly string[] => [`${scope}${prop}: ${value}`]),
            Match.when({ type: 'rule' }, ({ selector, nodes: held }) => declarations(held, `${scope}${selector} `)),
            Match.when({ type: 'atrule' }, ({ name, params, nodes: held = [] }) => declarations(held, `@${name} ${params} `)),
            Match.orElse(() => []),
        ),
    );

// --- [TESTS] ---------------------------------------------------------------------------

describe(Theme, () => {
    it.each([
        { role: 'fill', part: 'accent', tone: '#2266cc40' },
        { role: 'stroke', part: 'accent', tone: '#00338866' },
        { role: 'stroke', part: 'shared', tone: '#33445580' },
        { role: 'fill', part: 'unstyled', tone: '#888888' },
    ] as const)('tones the $role of part $part $tone', ({ role, part, tone }) => {
        assert.strictEqual(THEME.tone(role, part).toHex(), tone);
    });

    it('finds each paint too faint on a backdrop, as its opacity composites it', () => {
        const theme = Theme.make({ color: Color.of(Color.gamuts.sRGB.space, [0x77 / 255, 0x77 / 255, 0x77 / 255]), parts: { accent: { fill: BLACK, opacity: 0.5 } } });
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
            Theme.make({ color: THEME.color })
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

    it('pairs the paints two schemes change and states once those they share', () => {
        const light = Theme.make({ color: BLACK, parts: { steady: { fill: BLUE } } });
        const dark = Theme.make({ color: WHITE, parts: { steady: { fill: BLUE }, night: { fill: WHITE } } });
        assert.deepStrictEqual(declarations(parse(Theme.adaptiveCss({ light, dark })).nodes), ['svg:root color-scheme: light dark', 'svg color: light-dark(rgba(0, 0, 0), rgba(255, 255, 255))', '.night fill: light-dark(currentColor, rgba(255, 255, 255))', '.steady fill: rgba(51, 102, 204)']);
    });

    it('restates paints beyond sRGB for P3 displays after an sRGB fallback', () => {
        const light = Theme.make({ color: BLACK, parts: { accent: { fill: Color.of(Color.gamuts.P3.space, [1, 0, 0]) } } });
        const dark = Theme.make({ color: WHITE, parts: { accent: { fill: Color.of(Color.gamuts.P3.space, [0, 1, 0]) } } });
        const [fallback, ...wide] = declarations(parse(Theme.adaptiveCss({ light, dark })).nodes).slice(2);
        assert.match(String(fallback), /^\.accent fill: light-dark\(rgba\([^\)]+\), rgba\([^\)]+\)\)$/v);
        assert.deepStrictEqual(wide, ['@media (color-gamut:p3) .accent fill: light-dark(color(display-p3 1 0 0), color(display-p3 0 1 0))']);
    });

    it.effect.each([
        { fault: 'a part name no class selector reads', parts: { '1invalid': { fill: '#fff' } } },
        { fault: 'a part name of two words', parts: { 'a b': { fill: '#fff' } } },
        { fault: 'a part that paints nothing', parts: { accent: {} } },
        { fault: 'opacity above 1', parts: { accent: { opacity: 1.1 } } },
        { fault: 'negative opacity', parts: { accent: { fillOpacity: -0.1 } } },
    ])(
        'refuses $fault',
        Effect.fnUntraced(function* ({ parts }) {
            assertInstanceOf(yield* Effect.flip(Schema.decodeEffect(Theme)({ color: '#000', parts })), Schema.SchemaError);
        }),
    );
});
