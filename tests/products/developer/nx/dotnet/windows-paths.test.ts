import plugin from '@rasm/nx-dotnet';
import { Workspace } from '@rasm/testing/nx/workspace';
import { expect, vi } from 'vitest';
import { test } from '#/analyzer';

vi.mock(import('node:path'), async (actual) => {
    const { windows } = await import('@rasm/testing/nx/windows-path');
    return windows(await actual());
});

// --- [COMPOSITION] ---------------------------------------------------------------------

test('states posix roots, inputs, outputs, and edges for nested, Yak, and parent-relative projects under Windows path separators', async ({ workspace, report }) => {
    const graph = await workspace
        .write({
            'Workspace.slnx': '<Solution />\n',
            'build/Shared.props': '<Project />\n',
            'src/apps/App/App.csproj': '<Project Sdk="Microsoft.NET.Sdk" />\n',
            'src/apps/App/manifest.yml': 'name: app-plugin\nversion: $version\nauthors:\n  - Suite\ndescription: Rhino plugin\n',
            'src/apps/App.Tests/App.Tests.csproj': '<Project Sdk="Microsoft.NET.Sdk" />\n',
            'libs/Core/Core.csproj': '<Project Sdk="Microsoft.NET.Sdk" />\n',
            ...report({
                'src/apps/App/App.csproj': {
                    publishable: true,
                    versioned: true,
                    platforms: ['macOS'],
                    inputs: ['build/Shared.props'],
                    bases: ['src/apps/App/bin', 'src/apps/App/obj'],
                    references: [{ root: 'libs/Core', declared: 'src/apps/App/App.csproj', linked: true, namedOutput: false }],
                    evaluated: { outputs: ['src/apps/App/bin/Debug'], published: ['src/apps/App/publish/Debug'], packed: 'artifacts/package/debug' },
                },
                'src/apps/App.Tests/App.Tests.csproj': { test: true, testResults: 'artifacts/test/src/apps/App.Tests/App.Tests.csproj', references: [{ root: 'src/apps/App', declared: 'src/apps/App.Tests/App.Tests.csproj', linked: true, namedOutput: false }] },
                'libs/Core/Core.csproj': { releases: { shipped: 'libs/Core/AnalyzerReleases.Shipped.md', unshipped: 'libs/Core/AnalyzerReleases.Unshipped.md' } },
            }),
        })
        .graph(plugin);

    expect([Workspace.unportable(graph), graph.dependencies['App'], graph.dependencies['App.Tests']]).toStrictEqual([[], [{ source: 'App', target: 'Core', type: 'static' }], [{ source: 'App.Tests', target: 'App', type: 'static' }]]);
});
