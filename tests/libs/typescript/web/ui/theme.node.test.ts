import { assert, it } from '@effect/vitest';
import { Theme } from '@rasm/web-ui/theme';
import { ThemePlugin } from '@rasm/web-ui/theme.node';
import { type AtRule, type ChildNode, parse } from 'postcss';
import { build } from 'vite';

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
    const output = await build({
        configFile: false,
        logLevel: 'silent',
        plugins: [ThemePlugin(Theme.make({ containers: { measure: 42, columns: 3 } })), { name: 'layout', resolveId: { filter, handler: (id) => id }, load: { filter, handler: () => css } }],
        build: { write: false, cssMinify: false, rolldownOptions: { input: 'layout.css' } },
    });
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
