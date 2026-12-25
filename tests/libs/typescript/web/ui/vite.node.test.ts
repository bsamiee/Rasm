import { Buffer } from 'node:buffer';
import { mkdtempDisposableSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { assert, it } from '@effect/vitest';
import { Theme } from '@rasm/web-ui/theme';
import { uiVite } from '@rasm/web-ui/vite.node';
import { build, type Rolldown } from 'vite';

// --- [OPERATIONS] ----------------------------------------------------------------------

const textOf = (file: Rolldown.OutputAsset | Rolldown.OutputChunk) => (file.type === 'chunk' ? file.code : Buffer.from(file.source).toString());

// --- [TESTS] ---------------------------------------------------------------------------

it('compiles the queries a site names for its baseline, and leaves a scheme to the page', async () => {
    using site = mkdtempDisposableSync(join(tmpdir(), 'ui-vite-'));
    writeFileSync(join(site.path, 'site.css'), '@custom-media --narrow (width < 40rem);\n@media (--narrow) { main { color: light-dark(white, black); } }\n');
    const result = await build({ configFile: false, logLevel: 'silent', root: site.path, plugins: [uiVite(Theme.of({}))], build: { write: false, rolldownOptions: { input: join(site.path, 'site.css') } } });
    assert('output' in result);
    const written = result.output.map(textOf).join('\n');

    assert.notInclude(written, '--narrow');
    assert.include(written, 'light-dark(');
});

it("serves a site's theme as a stylesheet, and as text for a shadow root", async () => {
    const filter = { id: /^entry$/v };
    const result = await build({
        configFile: false,
        logLevel: 'silent',
        plugins: [uiVite(Theme.of({ focusRing: 3.25 })), { name: 'entry', resolveId: { filter, handler: (id) => id }, load: { filter, handler: () => "import 'virtual:@rasm/web-ui/theme.css'; import text from 'virtual:@rasm/web-ui/theme.css?inline'; globalThis.theme = text;" } }],
        build: { write: false, minify: false, rolldownOptions: { input: 'entry' } },
    });
    assert('output' in result);
    const written = result.output.map((file) => ({ kind: file.fileName.replace(/^.*\./v, ''), holds: textOf(file).includes('--focus-ring: 3.25px') }));

    assert.sameDeepMembers(written, [
        { kind: 'js', holds: true },
        { kind: 'css', holds: true },
    ]);
});
