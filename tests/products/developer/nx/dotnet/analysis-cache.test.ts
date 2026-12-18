import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-dotnet';
import { matchError } from '@rasm/testing-nx/match-error';
import type { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/analyzer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIBRARY = '<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n  </PropertyGroup>\n</Project>\n';

// --- [OPERATIONS] ----------------------------------------------------------------------

const counted = (workspace: Workspace, folder: string) => {
    const dotnet = execFileSync(...workspace.spawned('sh', ['-c', 'command -v dotnet'], { encoding: 'utf-8' })).trim();
    const stdinLog = join(folder, 'stdin.log');
    workspace.commands({ dotnet: `case "$1" in *MsbuildAnalyzer.dll) echo analyzed >> ${folder}/analyses.log; body=$(cat); printf '%s\\n---\\n' "$body" >> ${stdinLog}; printf '%s' "$body" | ${dotnet} "$@"; exit $? ;; esac\nexec ${dotnet} "$@"` }, { folder });
    return {
        folder,
        analyses: () => (existsSync(join(folder, 'analyses.log')) ? readFileSync(join(folder, 'analyses.log'), 'utf-8').trim().split('\n').length : 0),
        batches: () =>
            existsSync(stdinLog)
                ? readFileSync(stdinLog, 'utf-8')
                      .split('\n---\n')
                      .filter((chunk) => chunk.length > 0)
                      .map((chunk) => chunk.split('\n').filter((line) => line.length > 0))
                : [],
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('analysis cache', () => {
    test('refuses an absent dotnet instead of selecting no .NET work when the graph is required', async ({ workspace, scratch }) => {
        vi.stubEnv('NX_DOTNET_REQUIRE_PROJECT_GRAPH', 'true');
        workspace.commands({}, { folder: scratch('dotnet-required-'), path: '' });

        const graph = workspace.write({ 'apps/App/App.csproj': LIBRARY }).graph(plugin);

        await expect(graph).rejects.toSatisfy(matchError(/MSBuild: missing \(dotnet\)/v));
    });

    test('honors missed files by evaluating only the modified project instead of unrelated cached projects', async ({ workspace, scratch }) => {
        const shim = counted(workspace, scratch('dotnet-incremental-'));
        workspace.write({ 'apps/App/App.csproj': LIBRARY, 'libs/Other/Other.csproj': LIBRARY });
        const before = await workspace.graph(plugin);

        workspace.write({ 'apps/App/App.csproj': LIBRARY.replace('</PropertyGroup>', '  <Description>Updated</Description>\n  </PropertyGroup>') });
        const after = await workspace.graph(plugin);

        expect([Record.keys(before.nodes).toSorted(), Record.keys(after.nodes).toSorted(), shim.analyses(), shim.batches()]).toStrictEqual([['App', 'Other'], ['App', 'Other'], 2, [['apps/App/App.csproj', 'libs/Other/Other.csproj'], ['apps/App/App.csproj']]]);
    });

    test('reuses the analysis when ambient shell environment variables change, and analyzes again once global.json lands', async ({ workspace, scratch }) => {
        const shim = counted(workspace, scratch('dotnet-counted-'));
        const read = async () => {
            const { nodes } = await workspace.write({ 'apps/App/App.csproj': LIBRARY }).graph(plugin);
            return Record.keys(nodes);
        };
        const first = await read();
        vi.stubEnv('UNRELATED_SHELL_NOISE', 'changed');
        const second = await read();
        const reused = shim.analyses();

        workspace.write({ 'global.json': '{}\n' });
        const third = await read();

        expect([[first, second, third], reused, shim.analyses()]).toStrictEqual([[['App'], ['App'], ['App']], 1, 2]);
    });

    test.for([
        { kind: 'Directory.Build.props MSBuild probes for', added: 'apps/Directory.Build.props', text: '<Project />\n' },
        { kind: '.editorconfig no evaluation probes for', added: 'apps/.editorconfig', text: 'root = false\n' },
    ])('analyzes again once $kind lands in a folder above the project, and hashes it in build', async ({ added, text }, { workspace, scratch }) => {
        const shim = counted(workspace, scratch('dotnet-counted-'));
        const read = async () => {
            const { nodes } = await workspace.write({ 'apps/App/App.csproj': LIBRARY, 'apps/App/App.cs': 'class App;\n' }).graph(plugin);
            return nodes['App']?.data.targets?.['build']?.inputs ?? [];
        };
        const before = await read();
        await read();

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

        workspace.write({ 'apps/.editorconfig': null });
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

        await expect(workspace.graph(plugin)).rejects.toSatisfy(matchError(/^The project file could not be loaded\. /v));
        await expect(workspace.graph(plugin)).rejects.toSatisfy(matchError(/^The project file could not be loaded\. /v));

        expect(shim.analyses()).toBe(2);
    });
});

describe('analyzer process', () => {
    test('infers every project of another ecosystem and no MSBuild project where no folder of PATH holds dotnet, warning once', async ({ workspace, scratch }) => {
        vi.stubEnv('NX_DOTNET_REQUIRE_PROJECT_GRAPH', undefined);
        workspace.commands({}, { folder: scratch('dotnet-absent-'), path: '' });
        const logged = vi.spyOn(console, 'warn').mockReturnValue(undefined);

        const graph = await workspace.write({ 'package.json': Formatter.formatJson({ name: '@fixture/root', workspaces: ['tools/*'] }), 'tools/web/package.json': Formatter.formatJson({ name: '@fixture/web' }), 'apps/App/App.csproj': LIBRARY, 'libs/Core/Core.csproj': LIBRARY }).graph(plugin);

        expect([Record.keys(graph.nodes).toSorted(), logged.mock.calls.filter((call) => call.join(' ').includes('MSBuild: missing (dotnet)')).length]).toStrictEqual([['@fixture/web'], 1]);
    });

    test('refuses an analyzer running past NX_DOTNET_PROJECT_GRAPH_TIMEOUT seconds, naming the variable and no file, as one analysis reads them all', async ({ workspace, scratch }) => {
        vi.stubEnv('NX_DOTNET_PROJECT_GRAPH_TIMEOUT', '1');
        workspace.commands({ dotnet: '[ "$1" = publish ] && /bin/mkdir -p "$4" && exec /usr/bin/touch "$4/MsbuildAnalyzer.dll"\nexec /bin/sleep 20' }, { folder: scratch('dotnet-hanging-'), path: '' });

        const graph = workspace.write({ 'apps/App/App.csproj': LIBRARY }).graph(plugin);

        await expect(graph).rejects.toSatisfy(matchError(/timed out after 1s, NX_DOTNET_PROJECT_GRAPH_TIMEOUT sets the limit in seconds\)$/v));
        await expect(graph).rejects.toHaveProperty(['cause', 'errors', 0, 'errors', 0, 0], null);
    });

    test('refuses a report it cannot decode, naming the analyzer', async ({ workspace, scratch }) => {
        workspace.commands({ dotnet: '[ "$1" = --version ] && exec /bin/echo 10.0.100\n[ "$1" = publish ] && /bin/mkdir -p "$4" && exec /usr/bin/touch "$4/MsbuildAnalyzer.dll"\necho Unhandled exception. System.IO.FileNotFoundException' }, { folder: scratch('dotnet-garbled-'), path: '' });

        await expect(workspace.write({ 'apps/App/App.csproj': LIBRARY }).graph(plugin)).rejects.toSatisfy(matchError(/MsbuildAnalyzer\.dll: undecodable/v));
    });
});
