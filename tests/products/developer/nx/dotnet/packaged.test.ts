import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-dotnet';
import { Workspace } from '@rasm/testing/nx/workspace';
import { describe, expect, vi } from 'vitest';
import { test } from '#/analyzer';

const analyzerTemp = await vi.hoisted(async () => {
    const [fs, os, path] = await Promise.all([import('node:fs'), import('node:os'), import('node:path')]);
    return fs.mkdtempDisposableSync(path.join(os.tmpdir(), 'dotnet-package-'));
});

vi.mock(import('node:url'), async (actual) => {
    const url = await actual();
    return { ...url, fileURLToPath: (at) => url.fileURLToPath(at).replace(/^.*(?=[/\\]analyzer[/\\]dist[/\\]MsbuildAnalyzer\.dll$)/u, () => analyzerTemp.path) };
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIBRARY = '<Project Sdk="Microsoft.NET.Sdk" />\n';

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = test.extend('removed', { scope: 'file', auto: true }, ({}, { onCleanup }) => {
    onCleanup(() => {
        analyzerTemp[Symbol.dispose]();
    });
});

describe('packaged analyzer', () => {
    it('infers no MSBuild project where the package ships no analyzer and launches nothing, warning once', async ({ workspace, analyzer, report }) => {
        vi.stubEnv('NX_DOTNET_REQUIRE_PROJECT_GRAPH', undefined);
        const logged = vi.spyOn(console, 'warn').mockReturnValue(undefined);
        Workspace.replacePath(analyzer.folder, { dotnet: `echo launched >> ${analyzer.folder}/launches.log\nexec /bin/cat ${analyzer.report}` });

        const graph = await workspace.write({ 'Workspace.slnx': '<Solution />\n', 'apps/App/App.csproj': LIBRARY, ...report({ 'apps/App/App.csproj': {} }) }).graph(plugin);

        expect([graph.nodes, existsSync(join(analyzer.folder, 'launches.log')) && readFileSync(join(analyzer.folder, 'launches.log'), 'utf-8'), logged.mock.calls.filter((call) => /MsbuildAnalyzer\.dll absent$/u.test(call.join(' '))).length]).toStrictEqual([{}, false, 1]);
    });
});
