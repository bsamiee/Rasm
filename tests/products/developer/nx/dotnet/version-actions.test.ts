import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { FsTree, flushChanges } from '@nx/devkit/internal';
import plugin from '@rasm/nx-dotnet';
import DotnetVersionActions from '@rasm/nx-dotnet/version-actions';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect } from 'vitest';
import { test } from '#/msbuild-analyzer';

// --- [OPERATIONS] ----------------------------------------------------------------------

const evaluated = (workspace: Workspace) => execFileSync(...workspace.spawned('dotnet', ['msbuild', 'libs/Lib/Lib.csproj', '-getProperty:Version'], { encoding: 'utf-8' })).trim();

// --- [FIXTURES] ------------------------------------------------------------------------

const RELEASES = {
    header: '; Unshipped analyzer release\n; https://github.com/dotnet/roslyn/blob/main/src/RoslynAnalyzers/Microsoft.CodeAnalysis.Analyzers/ReleaseTrackingAnalyzers.Help.md\n',
    table: '\n### New Rules\n\nRule ID | Category | Severity | Notes\n--------|----------|----------|-------\n',
    shipped: '; Shipped analyzer releases\n',
    rules: { Lib: 'LIB0001 | Usage | Warning | Lib rule\n', Rules: 'RUL0001 | Design | Error | Rules rule\n' },
};
const FILES = {
    'libs/Lib/Lib.csproj': '<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n    <Version>1.2.0</Version>\n  </PropertyGroup>\n  <ItemGroup>\n    <ProjectReference Include="../Rules/Rules.csproj" />\n  </ItemGroup>\n</Project>\n',
    'libs/Lib/AnalyzerReleases.Shipped.md': RELEASES.shipped,
    'libs/Lib/AnalyzerReleases.Unshipped.md': RELEASES.header + RELEASES.table + RELEASES.rules.Lib,
    'libs/Rules/Rules.csproj': '<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n  </PropertyGroup>\n</Project>\n',
    'libs/Rules/AnalyzerReleases.Shipped.md': RELEASES.shipped,
    'libs/Rules/AnalyzerReleases.Unshipped.md': RELEASES.header + RELEASES.table + RELEASES.rules.Rules,
};

const it = test.extend('release', ({ workspace }) =>
    async (manifest = FILES['libs/Lib/Lib.csproj']) => {
        const graph = await workspace.write({ ...FILES, 'libs/Lib/Lib.csproj': manifest }).graph(plugin);
        const tree = new FsTree(workspace.root, false);
        return { actions: await Workspace.versionActions(DotnetVersionActions, { tree, graph, project: 'Lib' }), tree };
    });

// --- [TESTS] ---------------------------------------------------------------------------

describe('release of a packable project stating its Version', () => {
    it('writes the version MSBuild then evaluates, and moves the unshipped rules of the project and its unreleased reference under the release', async ({ workspace, release }) => {
        const { actions, tree } = await release();

        await actions.updateProjectVersion(tree, '1.3.0');
        flushChanges(workspace.root, tree.listChanges());

        const read = (file: string) => readFileSync(join(workspace.root, file), 'utf-8');

        expect({ version: evaluated(workspace), shipped: [read('libs/Lib/AnalyzerReleases.Shipped.md'), read('libs/Rules/AnalyzerReleases.Shipped.md')], unshipped: [read('libs/Lib/AnalyzerReleases.Unshipped.md'), read('libs/Rules/AnalyzerReleases.Unshipped.md')] }).toStrictEqual({
            version: '1.3.0',
            shipped: Object.values(RELEASES.rules).map((rule) => `${RELEASES.shipped}\n## Release 1.3.0\n${RELEASES.table}${rule}`),
            unshipped: [RELEASES.header, RELEASES.header],
        });
    });

    it('writes a prerelease version and leaves the unshipped rules in place', async ({ workspace, release }) => {
        const { actions, tree } = await release();

        await actions.updateProjectVersion(tree, '1.3.0-alpha.1');
        flushChanges(workspace.root, tree.listChanges());

        const read = (file: string) => readFileSync(join(workspace.root, file), 'utf-8');

        expect([evaluated(workspace), read('libs/Lib/AnalyzerReleases.Shipped.md'), read('libs/Lib/AnalyzerReleases.Unshipped.md')]).toStrictEqual(['1.3.0-alpha.1', FILES['libs/Lib/AnalyzerReleases.Shipped.md'], FILES['libs/Lib/AnalyzerReleases.Unshipped.md']]);
    });

    it.for([
        { form: 'opening with a byte order mark', manifest: `\uFEFF${FILES['libs/Lib/Lib.csproj']}`, version: '1.3.0' },
        { form: 'containing an XML comment with </Version>', manifest: FILES['libs/Lib/Lib.csproj'].replace('<Version>1.2.0</Version>', '<Version>1.2.0<!-- </Version> --></Version>'), version: '1.4.0' },
    ])('reads and writes Version in a file $form', async ({ manifest, version }, { workspace, release }) => {
        const { actions, tree } = await release(manifest);

        await expect(actions.readCurrentVersionFromSourceManifest(tree)).resolves.toHaveProperty('currentVersion', '1.2.0');

        await actions.updateProjectVersion(tree, version);
        flushChanges(workspace.root, tree.listChanges());

        expect(evaluated(workspace)).toBe(version);
    });
});

describe('readCurrentVersionFromRegistry', () => {
    test('reads the highest version any NuGet source lists, prereleases included', async ({ workspace, scratch }) => {
        const tree = new FsTree(workspace.root, false);
        const actions = await Workspace.versionActions(DotnetVersionActions, { tree, graph: { nodes: { Lib: { name: 'Lib', type: 'lib', data: { root: 'libs/Lib' } } }, dependencies: {} }, project: 'Lib' });
        workspace.commands(
            {
                dotnet: `case " $* " in *" --prerelease "*) feed='{ "id": "Lib", "version": "1.10.0-alpha.10" }, { "id": "Lib", "version": "1.10.0-alpha.2" }' ;; esac\necho '{ "version": 2, "problems": [], "searchResult": [{ "sourceName": "feed", "packages": ['"$feed"'] }, { "sourceName": "nuget.org", "packages": [{ "id": "Lib", "version": "1.2.0" }, { "id": "Lib", "version": "1.9.0" }] }] }'`,
            },
            { folder: scratch('dotnet-search-'), path: '' },
        );

        const read = await actions.readCurrentVersionFromRegistry(tree, {});

        expect(read?.currentVersion).toBe('1.10.0-alpha.10');
    });
});
