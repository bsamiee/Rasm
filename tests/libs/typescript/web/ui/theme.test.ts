import { assert, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { FontFallback } from '@rasm/typography/font/fallback';
import { TypeScale } from '@rasm/typography/scale';
import { ErrorSummary } from '@rasm/web-ui/form/error-summary';
import { Theme } from '@rasm/web-ui/theme';
import { Duration, Effect, Option, Record, Result, Schema } from 'effect';
import { type AtRule, type ChildNode, parse } from 'postcss';
import { describe } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const theme = {
    color: ColorScheme.default,
    type: TypeScale.make({
        progression: { _tag: 'Fluid', width: { min: 320, max: 1280 }, size: { min: 16, max: 20 }, ratio: { min: 1.2, max: 1.25 }, relativeTo: 'viewport-width' },
        range: { negative: 2, positive: 3 },
        leading: [
            { size: 16, ratio: 1.5 },
            { size: 40, ratio: 1.2 },
        ],
        tracking: [
            { size: 16, em: 0 },
            { size: 40, em: -0.02 },
        ],
    }),
    fonts: { body: { families: [String.raw`A"pec\Lab`, 'sans-serif'], fallback: FontFallback.make({ local: ['Test"Font'], sizeAdjust: 1.05, ascentOverride: 0.8, descentOverride: 0.2, lineGapOverride: 0 }) }, heading: { families: ['Heading\nFont', 'serif'] }, code: { families: ['ui-monospace', 'Mono'] } },
    space: { ratio: 2, steps: { negative: 3, positive: 2 }, pairs: [[-3, 2]] },
    radius: 0.5,
    motion: { base: Duration.millis(200), ratio: 2, steps: 3, bounce: 0.4 },
    elevation: { levels: 3, ratio: 2, strength: 0.125 },
    layers: ['underlay', 'raised', 'sticky'],
    containers: { measure: 42, columns: 4 },
} satisfies Parameters<typeof Theme.make>[0];

// --- [OPERATIONS] ----------------------------------------------------------------------

const rules = (nodes: readonly ChildNode[], name: string) => nodes.filter((node): node is AtRule => node.type === 'atrule' && node.name === name);

const declarations = (nodes: readonly ChildNode[]) =>
    Record.fromEntries(
        nodes
            .values()
            .filter((node) => node.type === 'decl')
            .map(({ prop, value }) => [prop, value] as const),
    );

const rootTokens = (nodes: readonly ChildNode[], selector = ':root') => declarations(nodes.flatMap((node) => (node.type === 'rule' && node.selector === selector ? node.nodes : [])));

const token = (tokens: Readonly<Record<string, string>>, name: string) => Option.getOrThrow(Record.get(tokens, name));

const atRuleNodes = (nodes: readonly ChildNode[], name: string, params: string) =>
    rules(nodes, name)
        .filter((rule) => rule.params === params)
        .flatMap(({ nodes: children = [] }) => children);

const tokenNodes = (nodes: readonly ChildNode[]) => atRuleNodes(nodes, 'layer', 'tokens');

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('theme contract', () => {
    it.effect.each([
        { name: 'space must supply all stylesheet steps', patch: { space: { ...theme.space, steps: { negative: 2, positive: 2 } } }, violation: 'space' },
        { name: 'custom pair must use available steps', patch: { space: { ...theme.space, pairs: [[-4, 2]] as const } }, violation: 'space' },
        { name: 'motion bounce excludes one', patch: { motion: { ...theme.motion, bounce: 1 } }, violation: 'motion' },
        { name: 'elevation supplies at least three shadows', patch: { elevation: { ...theme.elevation, levels: 2 } }, violation: 'elevation' },
        { name: 'named layers must support sticky surfaces', patch: { layers: ['raised'] as const }, violation: 'layers' },
        { name: 'container breakpoints start at two columns', patch: { containers: { ...theme.containers, columns: 1 } }, violation: 'containers' },
        { name: 'radius cannot be negative', patch: { radius: -0.25 }, violation: 'radius' },
    ])(
        '$name',
        Effect.fnUntraced(function* ({ patch, violation }) {
            const issue = yield* Effect.flip(Theme.makeEffect({ ...theme, ...patch }));
            assert.strictEqual(ErrorSummary.lines(issue)[0]?.path[0], violation);
        }),
    );

    it('emits a cascade, typed lengths, fluid spacing, typography, stacking and container breakpoints', () => {
        const built = Theme.make(theme);
        const css = built.toCss().pipe(Result.getOrThrow, parse);
        const tokens = rootTokens(tokenNodes(css.nodes));
        assert.strictEqual(rules(css.nodes, 'layer')[0]?.params, 'reset, tokens, base, vendor, components, motion, app');
        assert.deepInclude(tokens, {
            '--radius': 'calc(var(--text-0) * 0.5)',
            '--focus-ring': '2px',
            '--text-box-edge': 'cap alphabetic',
            '--font-code': 'ui-monospace, "Mono"',
            '--font-body': String.raw`"A\22 pec\5c Lab", "A\22 pec\5c Lab fallback", sans-serif`,
            '--font-heading': String.raw`"Heading\a Font", serif`,
            '--layer-raised': '2',
            '--layer-sticky': '3',
            '--measure': '42ch',
            '--shadow-3': '0 calc(var(--text-0) * 0.5) calc(var(--text-0) * 1) var(--color-shadow-key), 0 0 calc(var(--text-0) * 2) var(--color-shadow-ambient)',
        });
        assert.strictEqual(tokens['--space-s'], 'clamp(1rem, 0.9167rem + 0.4167vw, 1.25rem)');
        assert.strictEqual(tokens['--space-3xs-l'], 'clamp(0.125rem, -1.5rem + 8.125vw, 5rem)');
        assert.match(token(tokens, '--text-0'), /^clamp\(/v);
        assert.deepStrictEqual(built.mediaQueries(), ['--columns-2 (width >= 84ch)', '--columns-3 (width >= 126ch)', '--columns-4 (width >= 168ch)']);
        assert.deepStrictEqual(
            rules(css.nodes, 'custom-media').map(({ params }) => params),
            built.mediaQueries(),
        );
        assert.deepStrictEqual(declarations(atRuleNodes(css.nodes, 'property', '--radius')), { syntax: "'<length>'", inherits: 'true', 'initial-value': '0px' });
        assert.strictEqual(declarations(atRuleNodes(css.nodes, 'font-face', ''))['src'], String.raw`local("Test\22 Font")`);
    });

    it('emits shadow-safe CSS without @property rules, supports static scales, and emits optional glass tokens', () => {
        const staticTheme = Theme.make({
            ...theme,
            type: TypeScale.make({ progression: { _tag: 'Static', size: 16, ratio: 1.25 }, range: { negative: 1, positive: 2 }, leading: [{ size: 16, ratio: 1.4 }], tracking: [{ size: 16, em: 0 }] }),
            material: { backdrops: [Schema.decodeSync(Color.FromInput)('#000000'), Schema.decodeSync(Color.FromInput)('#ffffff')] },
        });
        const shadowCss = staticTheme.toShadowCss().pipe(Result.getOrThrow, parse);
        assert.deepStrictEqual(rules(shadowCss.nodes, 'property'), []);
        assert.deepStrictEqual(rules(shadowCss.nodes, 'custom-media'), []);
        const shadowTokens = rootTokens(tokenNodes(shadowCss.nodes), ':host, :host > [popover]');
        assert.strictEqual(shadowTokens['--space-s'], '1rem');
        assert.notInclude(token(shadowTokens, '--space-3xs'), 'NaN');
        assert.match(token(shadowTokens, '--glass-start'), /^light-dark\(/v);
        assert.match(token(shadowTokens, '--glass-hairline'), /^light-dark\(/v);
        assert.strictEqual(shadowTokens['--glass-saturate'], '1.75');

        const unlayered = staticTheme.toCss({ declarations: 'inline', layer: null }).pipe(Result.getOrThrow, parse);
        assert.deepStrictEqual(rules(unlayered.nodes, 'layer'), []);
        assert.deepStrictEqual(rules(unlayered.nodes, 'property'), []);
        assert.deepStrictEqual(rules(unlayered.nodes, 'custom-media'), []);
        assert.strictEqual(rootTokens(unlayered.nodes)['--space-s'], '1rem');
    });

    it('geometrically spaces motion durations and removes only spatial motion under reduced motion', () => {
        const sheet = Theme.make(theme).toCss().pipe(Result.getOrThrow, parse);
        const nodes = tokenNodes(sheet.nodes);
        const tokens = rootTokens(nodes);
        assert.match(token(tokens, '--ease-effects'), /^linear\(/v);
        assert.match(token(tokens, '--ease-spatial'), /^linear\(/v);
        assert.notStrictEqual(tokens['--ease-effects'], tokens['--ease-spatial']);
        const errors = ['effects', 'spatial'].map((family) => {
            const duration = (step: number) => Number.parseFloat(token(tokens, `--duration-${family}-${step}`));
            return { positive: duration(1) > 0, secondMatchesRatio: Math.abs(duration(2) - 2 * duration(1)) <= 1, thirdMatchesRatio: Math.abs(duration(3) - 4 * duration(1)) <= 2 };
        });
        assert.deepStrictEqual(errors, [
            { positive: true, secondMatchesRatio: true, thirdMatchesRatio: true },
            { positive: true, secondMatchesRatio: true, thirdMatchesRatio: true },
        ]);
        assert.deepStrictEqual(rootTokens(atRuleNodes(nodes, 'media', '(prefers-reduced-motion: reduce)')), { '--duration-spatial-1': '0s', '--duration-spatial-2': '0s', '--duration-spatial-3': '0s' });
    });

    it.effect.prop(
        'preserves cascade and shadow-CSS invariants across arbitrary theme geometry parameters',
        { radius: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 4 })), focusRing: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 6 })), measure: Schema.Int.check(Schema.isBetween({ minimum: 30, maximum: 90 })), columns: Schema.Int.check(Schema.isBetween({ minimum: 2, maximum: 5 })) },
        Effect.fnUntraced(function* ({ radius, focusRing, measure, columns }) {
            const built = yield* Theme.makeEffect({ ...theme, radius, focusRing, containers: { measure, columns } });
            const pageCss = built.toCss().pipe(Result.getOrThrow, parse);
            const shadowCss = built.toShadowCss().pipe(Result.getOrThrow, parse);
            assert.strictEqual(rules(pageCss.nodes, 'layer')[0]?.params, 'reset, tokens, base, vendor, components, motion, app');
            assert.lengthOf(rules(pageCss.nodes, 'custom-media'), columns - 1);
            assert.deepStrictEqual(rules(shadowCss.nodes, 'property'), []);
            assert.deepStrictEqual(rules(shadowCss.nodes, 'custom-media'), []);
            assert.strictEqual(rootTokens(tokenNodes(shadowCss.nodes), ':host, :host > [popover]')['--focus-ring'], `${focusRing}px`);
        }),
        { arbitrary: { seed: 2026 } },
    );
});
