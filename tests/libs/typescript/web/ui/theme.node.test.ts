import { assert, it } from '@effect/vitest';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { FontFallback } from '@rasm/typography/font/fallback';
import { TypeScale } from '@rasm/typography/scale';
import { Theme } from '@rasm/web-ui/theme';
import { ThemePlugin } from '@rasm/web-ui/theme.node';
import { Duration } from 'effect';
import { type AtRule, type ChildNode, parse } from 'postcss';
import { build } from 'vite';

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

// --- [COMPOSITION] ---------------------------------------------------------------------

it('lowers theme queries without changing imports or overriding local definitions', async () => {
    const css = `@layer base, layout;
        @import "https://example.org/base;v=2.css" layer(base);
        @custom-media --columns-2 (width > 93ch);
        @media (--columns-2) { main { display: grid; } }
        @media (--columns-3) { nav { display: flex; } }`;
    const filter = { id: /^layout\.css$/v };
    const output = await build({ configFile: false, logLevel: 'silent', plugins: [ThemePlugin(Theme.make(theme)), { name: 'fixture:layout', resolveId: { filter, handler: (id) => id }, load: { filter, handler: () => css } }], build: { write: false, cssMinify: false, rolldownOptions: { input: 'layout.css' } } });
    assert('output' in output);
    const asset = output.output.find((file) => file.fileName.endsWith('.css'));
    assert(asset?.type === 'asset');
    assert(typeof asset.source === 'string');
    const { nodes } = parse(asset.source);
    assert.deepStrictEqual(
        rules(nodes, 'import').map(({ params }) => params),
        ['"https://example.org/base;v=2.css" layer(base)'],
    );
    assert.deepStrictEqual(
        rules(nodes, 'media').map(({ params }) => params),
        ['(width > 93ch)', '(width >= 126ch)'],
    );
});
