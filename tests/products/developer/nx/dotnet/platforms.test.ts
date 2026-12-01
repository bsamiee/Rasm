import { createDependencies, createNodes } from '@rasm/nx-dotnet';
import { describe, expect, vi } from 'vitest';
import { node, report, reported as it } from '#/analyzer';

vi.mock(import('node:process'), async (actual) => {
    const platform: NodeJS.Platform = 'darwin';
    return { ...(await actual()), platform };
});
vi.mock(import('@nx/devkit/internal'), async (actual) => ({ ...(await actual()), workspaceDataDirectory: 'tmp/project-graph-cache' }));

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROJECT = '<Project Sdk="Microsoft.NET.Sdk" />\n';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('os tags', () => {
    it.for([
        { platforms: ['macOS'], tags: ['os:darwin'] },
        { platforms: ['Windows'], tags: ['os:win32'] },
        { platforms: ['Linux'], tags: ['os:linux'] },
        { platforms: ['macOS', 'Windows'], tags: ['os:darwin', 'os:win32'] },
        { platforms: ['ios', 'maccatalyst', 'tvos'], tags: ['os:darwin'] },
        { platforms: ['MACOS'], tags: ['os:darwin'] },
        { platforms: ['Linux', 'Windows', 'macOS'], tags: [] },
        { platforms: ['Windows', 'browser'], tags: [] },
        { platforms: [], tags: [] },
    ])('name the platforms a project supporting $platforms is limited to, $tags', async ({ platforms, tags }, { workspace }) => {
        const graph = await workspace.write({ 'libs/Lib/Lib.csproj': PROJECT, ...report([node('libs/Lib/Lib.csproj', { platforms })]) }).graph({ createNodes, createDependencies });

        expect(graph.nodes['Lib']?.data.tags ?? []).toStrictEqual(tags);
    });

    it('sit between the release tag and the tags the project states', async ({ workspace }) => {
        const graph = await workspace.write({ 'libs/Lib/Lib.csproj': PROJECT, ...report([node('libs/Lib/Lib.csproj', { platforms: ['macOS'], versioned: true, packable: true, tags: ['host:rhino'] })]) }).graph({ createNodes, createDependencies });

        expect(graph.nodes['Lib']?.data.tags).toStrictEqual(['release', 'os:darwin', 'host:rhino']);
    });
});

describe('test--dotnet', () => {
    it.for([
        { platforms: ['macOS'], tested: true },
        { platforms: ['Linux', 'macOS'], tested: true },
        { platforms: ['Linux', 'Windows', 'macOS'], tested: true },
        { platforms: ['browser'], tested: true },
        { platforms: [], tested: true },
        { platforms: ['Windows'], tested: false },
        { platforms: ['Linux', 'Windows'], tested: false },
    ])('exists on macOS for a test project supporting $platforms ($tested), which builds and checks either way', async ({ platforms, tested }, { workspace }) => {
        const graph = await workspace.write({ 'tests/Tests/Tests.csproj': PROJECT, ...report([node('tests/Tests/Tests.csproj', { test: true, platforms })]) }).graph({ createNodes, createDependencies });

        const { targets = {} } = graph.nodes['Tests']?.data ?? {};
        expect(['test--dotnet', 'build--dotnet', 'check--dotnet-format'].map((target) => target in targets)).toStrictEqual([tested, true, true]);
    });

    it('exists for no project that tests nothing', async ({ workspace }) => {
        const graph = await workspace.write({ 'libs/Lib/Lib.csproj': PROJECT, ...report([node('libs/Lib/Lib.csproj', { platforms: ['macOS'] })]) }).graph({ createNodes, createDependencies });

        expect(graph.nodes['Lib']?.data.targets).not.toHaveProperty('test--dotnet');
    });
});

describe('edge of a project reference', () => {
    const implicit = [{ source: 'App', target: 'Lib', type: 'implicit' }];
    const stated = [{ source: 'App', target: 'Lib', type: 'static' }];

    it.for([
        { case: 'loading its assembly', linked: true, platforms: ['macOS'], edges: stated },
        { case: 'loading its assembly', linked: true, platforms: ['Windows'], edges: stated },
        { case: 'loading no assembly', linked: false, platforms: ['macOS'], edges: implicit },
        { case: 'loading no assembly', linked: false, platforms: ['Linux', 'Windows', 'macOS'], edges: implicit },
        { case: 'loading no assembly', linked: false, platforms: [], edges: implicit },
        { case: 'loading no assembly', linked: false, platforms: ['Windows'], edges: [] },
        { case: 'loading no assembly', linked: false, platforms: ['Linux', 'Windows'], edges: [] },
    ])('$case of a project supporting $platforms is $edges on macOS, as a host builds no build-only reference it cannot run', async ({ linked, platforms, edges }, { workspace }) => {
        const graph = await workspace
            .write({ 'apps/App/App.csproj': PROJECT, 'libs/Lib/Lib.csproj': PROJECT, ...report([node('apps/App/App.csproj', { references: [{ root: 'libs/Lib', declared: 'apps/App/App.csproj', linked }] }), node('libs/Lib/Lib.csproj', { platforms })]) })
            .graph({ createNodes, createDependencies });

        expect(graph.dependencies['App']).toStrictEqual(edges);
    });

    it.for([
        { platforms: ['macOS'], reads: true },
        { platforms: ['Windows'], reads: false },
    ])('loading no assembly of a project supporting $platforms brings ($reads) the files that project reads into the build of the project naming it', async ({ platforms, reads }, { workspace }) => {
        const nodes = [node('apps/App/App.csproj', { references: [{ root: 'libs/Lib', declared: 'apps/App/App.csproj', linked: false }] }), node('libs/Lib/Lib.csproj', { platforms, inputs: ['build/Lib.props'] })];

        const graph = await workspace.write({ 'apps/App/App.csproj': PROJECT, 'libs/Lib/Lib.csproj': PROJECT, 'build/Lib.props': '<Project />\n', ...report(nodes) }).graph({ createNodes, createDependencies });

        expect(graph.nodes['App']?.data.targets?.['build--dotnet']?.inputs?.includes('{workspaceRoot}/build/Lib.props')).toBe(reads);
    });
});

describe('native member', () => {
    it('a project depends on through NxImplicitDependency draws an implicit edge to the member named, so its build orders after that member', async ({ workspace }) => {
        const graph = await workspace
            .write({ 'package.json': JSON.stringify({ name: '@fixture/root', workspaces: ['native'] }), 'native/package.json': JSON.stringify({ name: 'native' }), 'libs/Lib/Lib.csproj': PROJECT, ...report([node('libs/Lib/Lib.csproj', { implicit: ['native'] })]) })
            .graph({ createNodes, createDependencies });

        expect(graph.dependencies['Lib']).toStrictEqual([{ source: 'Lib', target: 'native', type: 'implicit' }]);
    });
});
