import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-dotnet';
import { refused } from '@rasm/testing/errors';
import { Workspace } from '@rasm/testing/workspace';
import { Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/analyzer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIBRARY = '<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n  </PropertyGroup>\n</Project>\n';

// --- [MODELS] --------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const counted = (workspace: Workspace, folder: string) => {
    const dotnet = execFileSync(...workspace.spawned('sh', ['-c', 'command -v dotnet'], { encoding: 'utf-8' })).trim();
    Workspace.prependPath(folder, { dotnet: `case "$1" in *MsbuildAnalyzer.dll) echo analyzed >> ${folder}/analyses.log ;; esac\nexec ${dotnet} "$@"` });
    return { folder, analyses: () => (existsSync(join(folder, 'analyses.log')) ? readFileSync(join(folder, 'analyses.log'), 'utf-8').trim().split('\n').length : 0) };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('analysis cache', () => {
    test('refuses an absent dotnet instead of selecting no .NET work when the graph is required', async ({ workspace, scratch }) => {
        vi.stubEnv('NX_DOTNET_REQUIRE_PROJECT_GRAPH', 'true');
        Workspace.replacePath(scratch('dotnet-required-'), {});

        const graph = workspace.write({ 'apps/App/App.csproj': LIBRARY }).graph(plugin);

        await expect(graph).rejects.toSatisfy(refused(/no MSBuild project: dotnet absent/u));
    });

    test('reuses the analysis while no file the evaluation read changes, and analyzes again once global.json lands', async ({ workspace, scratch }) => {
        const shim = counted(workspace, scratch('dotnet-counted-'));
        const read = async () => {
            const { nodes } = await workspace.write({ 'apps/App/App.csproj': LIBRARY }).graph(plugin);
            return Record.keys(nodes);
        };
        const reads = [await read(), await read()];
        const reused = shim.analyses();

        workspace.write({ 'global.json': '{}\n' });
        reads.push(await read());

        expect([reads, reused, shim.analyses()]).toStrictEqual([[['App'], ['App'], ['App']], 1, 2]);
    });

    test.for([
        { kind: 'a Directory.Build.props MSBuild probes for', added: 'apps/Directory.Build.props', text: '<Project />\n' },
        { kind: 'an .editorconfig no evaluation probes for', added: 'apps/.editorconfig', text: 'root = false\n' },
    ])('analyzes again once $kind lands in a folder above the project, and hashes it in build', async ({ added, text }, { workspace, scratch }) => {
        const shim = counted(workspace, scratch('dotnet-counted-'));
        const read = async () => {
            const { nodes } = await workspace.write({ 'apps/App/App.csproj': LIBRARY, 'apps/App/App.cs': 'class App;\n' }).graph(plugin);
            return nodes['App']?.data.targets?.['build']?.inputs ?? [];
        };
        const [before] = [await read(), await read()];

        workspace.write({ [added]: text });
        const after = await read();

        expect([before.includes(`{workspaceRoot}/${added}`), after.includes(`{workspaceRoot}/${added}`), shim.analyses()]).toStrictEqual([false, true, 2]);
    });

    test('reuses the analysis after an edit to an .editorconfig above the project, and re-analyzes once it is removed', async ({ workspace, scratch }) => {
        const shim = counted(workspace, scratch('dotnet-counted-'));
        const read = async () => {
            const { nodes } = await workspace.graph(plugin);
            return nodes['App']?.data.targets?.['build']?.inputs ?? [];
        };
        workspace.write({ 'apps/App/App.csproj': LIBRARY, 'apps/App/App.cs': 'class App;\n', 'apps/.editorconfig': 'root = false\n' });
        const before = await read();

        workspace.write({ 'apps/.editorconfig': 'root = false\n\n[*.cs]\nindent_size = 2\n' });
        const afterEdit = await read();
        const afterEditAnalyses = shim.analyses();

        workspace.remove('apps/.editorconfig');
        const afterRemove = await read();

        expect([before.includes('{workspaceRoot}/apps/.editorconfig'), afterEdit.includes('{workspaceRoot}/apps/.editorconfig'), afterEditAnalyses, afterRemove.includes('{workspaceRoot}/apps/.editorconfig'), shim.analyses()]).toStrictEqual([true, true, 1, false, 2]);
    });

    test('states in the graph an edit to a file the project imports, read on the next graph', async ({ workspace }) => {
        const importing = '<Project Sdk="Microsoft.NET.Sdk">\n  <Import Project="../../build/Common.msbuild" />\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n  </PropertyGroup>\n</Project>\n';
        const before = await workspace.write({ 'apps/App/App.csproj': importing, 'build/Common.msbuild': '<Project />\n' }).graph(plugin);

        const after = await workspace.write({ 'build/Common.msbuild': '<Project>\n  <PropertyGroup>\n    <TestHost>rhino</TestHost>\n  </PropertyGroup>\n</Project>\n' }).graph(plugin);

        expect([before.nodes['App']?.data.metadata?.['host'], after.nodes['App']?.data.metadata?.['host']]).toStrictEqual([undefined, 'rhino']);
    });

    test('keeps no analysis MSBuild failed to evaluate, refusing the graph with its error on every read', async ({ workspace, scratch }) => {
        const shim = counted(workspace, scratch('dotnet-counted-'));
        workspace.write({ 'apps/App/App.csproj': LIBRARY, 'apps/Bad/Bad.csproj': '<Project Sdk="Microsoft.NET.Sdk">\n' });

        await expect(workspace.graph(plugin)).rejects.toSatisfy(refused(/^The project file could not be loaded\. /u));
        await expect(workspace.graph(plugin)).rejects.toSatisfy(refused(/^The project file could not be loaded\. /u));

        expect(shim.analyses()).toBe(2);
    });
});

describe('analyzer process', () => {
    test('infers every project of another ecosystem and no MSBuild project where no folder of PATH holds dotnet, warning once', async ({ workspace, scratch }) => {
        vi.stubEnv('NX_DOTNET_REQUIRE_PROJECT_GRAPH', undefined);
        Workspace.replacePath(scratch('dotnet-absent-'), {});
        const logged = vi.spyOn(console, 'warn').mockReturnValue(undefined);

        const graph = await workspace.write({ 'package.json': Schema.encodeSync(Json)({ name: '@fixture/root', workspaces: ['tools/*'] }), 'tools/web/package.json': Schema.encodeSync(Json)({ name: '@fixture/web' }), 'apps/App/App.csproj': LIBRARY, 'libs/Core/Core.csproj': LIBRARY }).graph(plugin);

        expect([Record.keys(graph.nodes).toSorted(), logged.mock.calls.filter((call) => call.join(' ').includes('no MSBuild project: dotnet absent')).length]).toStrictEqual([['@fixture/web'], 1]);
    });

    test('refuses an analyzer running past NX_DOTNET_PROJECT_GRAPH_TIMEOUT seconds, naming the variable and no file, as one analysis reads them all', async ({ workspace, scratch }) => {
        vi.stubEnv('NX_DOTNET_PROJECT_GRAPH_TIMEOUT', '1');
        Workspace.replacePath(scratch('dotnet-hanging-'), { dotnet: 'exec /bin/sleep 20' });

        const graph = workspace.write({ 'apps/App/App.csproj': LIBRARY }).graph(plugin);

        await expect(graph).rejects.toSatisfy(refused(/ran past 1s, NX_DOTNET_PROJECT_GRAPH_TIMEOUT sets the limit in seconds$/u));
        await expect(graph).rejects.toHaveProperty(['errors', 0, 'errors', 0, 0], null);
    });

    test('refuses a report it cannot decode, naming the command that builds the analyzer', async ({ workspace, scratch }) => {
        Workspace.replacePath(scratch('dotnet-garbled-'), { dotnet: 'echo Unhandled exception. System.IO.FileNotFoundException' });

        await expect(workspace.write({ 'apps/App/App.csproj': LIBRARY }).graph(plugin)).rejects.toSatisfy(refused(/MsbuildAnalyzer\.dll report unreadable, dotnet publish \S+\/analyzer\/MsbuildAnalyzer\.csproj --output \S+\/analyzer\/dist builds it: /u));
    });
});
