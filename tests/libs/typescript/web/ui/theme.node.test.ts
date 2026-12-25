import { assert, it, vi } from '@effect/vitest';
import { Theme } from '@rasm/web-ui/theme';
import { ThemePlugin } from '@rasm/web-ui/theme.node';
import { type AtRule, type ChildNode, parse } from 'postcss';
import { build, createLogger, type InlineConfig, type Logger } from 'vite';

// --- [OPERATIONS] ----------------------------------------------------------------------

const rules = (nodes: readonly ChildNode[], name: string) => nodes.filter((node): node is AtRule => node.type === 'atrule' && node.name === name);

const stylesheet = async (config: InlineConfig) => {
    const output = await build({ configFile: false, logLevel: 'silent', ...config });
    assert('output' in output);
    const asset = output.output.find((file) => file.fileName.endsWith('.css'));
    assert(asset?.type === 'asset');
    assert(typeof asset.source === 'string');
    return parse(asset.source).nodes;
};

// --- [TESTS] ---------------------------------------------------------------------------

it('lowers theme queries without changing imports or overriding local definitions', async () => {
    const css = `@layer base, layout;
        @import "https://example.org/base;v=2.css" layer(base);
        @custom-media --columns-2 (width > 93ch);
        @media (--columns-2) { main { display: grid; } }
        @media (--columns-3) { nav { display: flex; } }`;
    const filter = { id: /^layout\.css$/v };
    const nodes = await stylesheet({ plugins: [ThemePlugin(Theme.make({ containers: { measure: 42, columns: 3 } })), { name: 'layout', resolveId: { filter, handler: (id) => id }, load: { filter, handler: () => css } }], build: { write: false, cssMinify: false, rolldownOptions: { input: 'layout.css' } } });
    assert.deepStrictEqual(
        rules(nodes, 'import').map(({ params }) => params),
        ['"https://example.org/base;v=2.css" layer(base)'],
    );
    assert.deepStrictEqual(
        rules(nodes, 'media').map(({ params }) => params),
        ['(width > 93ch)', '(width >= 126ch)'],
    );
});

it('leaves no query definition in the theme it writes, and no warning about one', async () => {
    const customLogger = { ...createLogger('silent'), warn: vi.fn<Logger['warn']>() };
    const nodes = await stylesheet({ customLogger, plugins: [ThemePlugin(Theme.default)], build: { write: false, target: 'esnext', rolldownOptions: { input: 'virtual:@rasm/web-ui/theme.css' } } });
    assert.deepStrictEqual({ definitions: rules(nodes, 'custom-media').map(({ params }) => params), warnings: customLogger.warn.mock.calls }, { definitions: [], warnings: [] });
    assert.isNotEmpty(rules(nodes, 'layer'));
});
