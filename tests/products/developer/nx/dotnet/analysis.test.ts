import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createDependencies, createNodes } from '@rasm/nx-dotnet';
import { refused } from '@rasm/testing/errors';
import { replacePath, prependPath, type Workspace } from '@rasm/testing/nx';
import { Array, Option, Predicate } from 'effect';
import { describe, expect, vi } from 'vitest';
import { it } from '#/analyzer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIBRARY = '<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n  </PropertyGroup>\n</Project>\n';

// --- [OPERATIONS] ----------------------------------------------------------------------

const counted = (workspace: Workspace, folder: string) => {
    const dotnet = execFileSync(...workspace.spawned('sh', ['-c', 'command -v dotnet'], { encoding: 'utf-8' })).trim();
    mkdirSync(join(folder, 'sdk', '10.0.100'), { recursive: true });
    prependPath(folder, { dotnet: `case "$1" in *MsbuildAnalyzer.dll) echo analyzed >> ${folder}/analyses.log ;; esac\nexec ${dotnet} "$@"` });
    return { folder, analyses: () => (existsSync(join(folder, 'analyses.log')) ? readFileSync(join(folder, 'analyses.log'), 'utf-8').trim().split('\n').length : 0) };
};

const hashed = (workspace: Workspace, command: string) => execFileSync(...workspace.spawned('sh', ['-c', command], { encoding: 'utf-8' }));

const referencing = (dll: string) => `<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n  </PropertyGroup>\n  <ItemGroup>\n    <Reference Include="Host" HintPath="${dll}" />\n  </ItemGroup>\n</Project>\n`;

const runtime = (inputs: readonly unknown[] = []) => Array.findLast(inputs, (input) => (Predicate.hasProperty(input, 'runtime') && Predicate.isString(input.runtime) && input.runtime.startsWith('git ') ? Option.some(input.runtime) : Option.none()));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('analysis cache', () => {
    it('refuses an absent dotnet instead of selecting no .NET work when the graph is required', async ({ workspace, scratch }) => {
        vi.stubEnv('NX_DOTNET_REQUIRE_PROJECT_GRAPH', 'true');
        replacePath(scratch('dotnet-required-'), {});

        const graph = workspace.write({ 'apps/App/App.csproj': LIBRARY }).graph({ createNodes, createDependencies });

        await expect(graph).rejects.toSatisfy(refused(/no MSBuild project: dotnet absent/u));
    });

    it('reuses the analysis while no file the evaluation read changes, and analyzes again once an SDK lands beside the dotnet on PATH', async ({ workspace, scratch }) => {
        const shim = counted(workspace, scratch('dotnet-counted-'));
        const read = async () => {
            const { nodes } = await workspace.write({ 'apps/App/App.csproj': LIBRARY }).graph({ createNodes, createDependencies });
            return Object.keys(nodes);
        };
        const reads = [await read(), await read()];
        const reused = shim.analyses();

        mkdirSync(join(shim.folder, 'sdk', '11.0.100'), { recursive: true });
        reads.push(await read());

        expect([reads, reused, shim.analyses()]).toStrictEqual([[['App'], ['App'], ['App']], 1, 2]);
    });

    it.for([
        { kind: 'a Directory.Build.props MSBuild probes for', added: 'apps/Directory.Build.props', text: '<Project />\n' },
        { kind: 'an .editorconfig no evaluation probes for', added: 'apps/.editorconfig', text: 'root = false\n' },
    ])('analyzes again once $kind lands in a folder above the project, and hashes it in build--dotnet', async ({ added, text }, { workspace, scratch }) => {
        const shim = counted(workspace, scratch('dotnet-counted-'));
        const read = async () => {
            const { nodes } = await workspace.write({ 'apps/App/App.csproj': LIBRARY, 'apps/App/App.cs': 'class App;\n' }).graph({ createNodes, createDependencies });
            return nodes['App']?.data.targets?.['build--dotnet']?.inputs ?? [];
        };
        const [before] = [await read(), await read()];

        workspace.write({ [added]: text });
        const after = await read();

        expect([before.includes(`{workspaceRoot}/${added}`), after.includes(`{workspaceRoot}/${added}`), shim.analyses()]).toStrictEqual([false, true, 2]);
    });

    it('reuses the analysis after an edit to an .editorconfig above the project, which build--dotnet still hashes', async ({ workspace, scratch }) => {
        const shim = counted(workspace, scratch('dotnet-counted-'));
        const read = async () => {
            const { nodes } = await workspace.graph({ createNodes, createDependencies });
            return nodes['App']?.data.targets?.['build--dotnet']?.inputs ?? [];
        };
        workspace.write({ 'apps/App/App.csproj': LIBRARY, 'apps/App/App.cs': 'class App;\n', 'apps/.editorconfig': 'root = false\n' });
        const before = await read();

        workspace.write({ 'apps/.editorconfig': 'root = false\n\n[*.cs]\nindent_size = 2\n' });
        const after = await read();

        expect([before.includes('{workspaceRoot}/apps/.editorconfig'), after.includes('{workspaceRoot}/apps/.editorconfig'), shim.analyses()]).toStrictEqual([true, true, 1]);
    });

    it('states in the graph an edit to a file the project imports, read on the next graph', async ({ workspace }) => {
        const importing = '<Project Sdk="Microsoft.NET.Sdk">\n  <Import Project="../../build/Common.msbuild" />\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n  </PropertyGroup>\n</Project>\n';
        const before = await workspace.write({ 'apps/App/App.csproj': importing, 'build/Common.msbuild': '<Project />\n' }).graph({ createNodes, createDependencies });

        const after = await workspace.write({ 'build/Common.msbuild': '<Project>\n  <ItemGroup>\n    <NxTag Include="edited" />\n  </ItemGroup>\n</Project>\n' }).graph({ createNodes, createDependencies });

        expect([before.nodes['App']?.data.tags ?? [], after.nodes['App']?.data.tags ?? []]).toStrictEqual([['technology:dotnet'], ['technology:dotnet', 'edited']]);
    });

    it('keeps no analysis MSBuild failed to evaluate, refusing the graph with its error on every read', async ({ workspace, scratch }) => {
        const shim = counted(workspace, scratch('dotnet-counted-'));
        workspace.write({ 'apps/App/App.csproj': LIBRARY, 'apps/Bad/Bad.csproj': '<Project Sdk="Microsoft.NET.Sdk">\n' });

        await expect(workspace.graph({ createNodes, createDependencies })).rejects.toSatisfy(refused(/^The project file could not be loaded\. /u));
        await expect(workspace.graph({ createNodes, createDependencies })).rejects.toSatisfy(refused(/^The project file could not be loaded\. /u));

        expect(shim.analyses()).toBe(2);
    });
});

describe('files outside the workspace', () => {
    it('hashes a referenced file outside the workspace by its content, naming no path outside the workspace', async ({ workspace, scratch }) => {
        const dll = join(scratch('dotnet-outside-'), 'Host.dll');
        writeFileSync(dll, 'first');
        const graph = await workspace.write({ 'apps/App/App.csproj': referencing(dll) }).graph({ createNodes, createDependencies });
        const command = Option.getOrThrow(runtime(graph.nodes['App']?.data.targets?.['build--dotnet']?.inputs));
        const first = hashed(workspace, command);

        writeFileSync(dll, 'second');

        expect([first === hashed(workspace, command), command.includes(dll)]).toStrictEqual([false, false]);
    });

    it('writes the listing its hash reads again on a reused analysis once the listing is gone', async ({ workspace, scratch }) => {
        const dll = join(scratch('dotnet-outside-'), 'Host.dll');
        writeFileSync(dll, 'first');
        const shim = counted(workspace, scratch('dotnet-counted-'));
        const graph = await workspace.write({ 'apps/App/App.csproj': referencing(dll) }).graph({ createNodes, createDependencies });
        const command = Option.getOrThrow(runtime(graph.nodes['App']?.data.targets?.['build--dotnet']?.inputs));
        const first = hashed(workspace, command);
        rmSync(join(workspace.root, '.nx/workspace-data/dotnet-external'), { recursive: true });

        await workspace.graph({ createNodes, createDependencies });

        expect([hashed(workspace, command), shim.analyses()]).toStrictEqual([first, 1]);
    });
});

describe('analyzer process', () => {
    it('infers every project of another ecosystem and no MSBuild project where no folder of PATH holds dotnet, warning once', async ({ workspace, scratch }) => {
        vi.stubEnv('NX_DOTNET_REQUIRE_PROJECT_GRAPH', undefined);
        replacePath(scratch('dotnet-absent-'), {});
        const logged = vi.spyOn(console, 'warn').mockReturnValue(undefined);

        const graph = await workspace.write({ 'package.json': JSON.stringify({ name: '@fixture/root', workspaces: ['tools/*'] }), 'tools/web/package.json': JSON.stringify({ name: '@fixture/web' }), 'apps/App/App.csproj': LIBRARY, 'libs/Core/Core.csproj': LIBRARY }).graph({ createNodes, createDependencies });

        expect([Object.keys(graph.nodes).toSorted(), logged.mock.calls.filter((call) => call.join(' ').includes('no MSBuild project: dotnet absent')).length]).toStrictEqual([['@fixture/web'], 1]);
    });

    it('refuses an analyzer running past NX_DOTNET_PROJECT_GRAPH_TIMEOUT seconds, naming the variable and no file, as one analysis reads them all', async ({ workspace, scratch }) => {
        vi.stubEnv('NX_DOTNET_PROJECT_GRAPH_TIMEOUT', '1');
        replacePath(scratch('dotnet-hanging-'), { dotnet: 'exec /bin/sleep 20' });

        const graph = workspace.write({ 'apps/App/App.csproj': LIBRARY }).graph({ createNodes, createDependencies });

        await expect(graph).rejects.toSatisfy(refused(/ran past 1s, NX_DOTNET_PROJECT_GRAPH_TIMEOUT sets the limit in seconds$/u));
        await expect(graph).rejects.toHaveProperty(['errors', 0, 'errors', 0, 0], null);
    });

    it('refuses a report it cannot decode, naming the command that builds the analyzer', async ({ workspace, scratch }) => {
        replacePath(scratch('dotnet-garbled-'), { dotnet: 'echo Unhandled exception. System.IO.FileNotFoundException' });

        await expect(workspace.write({ 'apps/App/App.csproj': LIBRARY }).graph({ createNodes, createDependencies })).rejects.toSatisfy(refused(/MsbuildAnalyzer\.dll report unreadable, dotnet publish \S+\/analyzer\/MsbuildAnalyzer\.csproj --output \S+\/analyzer\/dist builds it: /u));
    });
});
