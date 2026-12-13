import { execFileSync, spawnSync } from 'node:child_process';
import { appendFileSync, existsSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import plugin from '@rasm/nx-dotnet';
import { refused } from '@rasm/testing/nx/refused';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Record } from 'effect';
import { describe, expect, type MockInstance, vi } from 'vitest';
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
const SHASUM = execFileSync('sh', ['-c', 'command -v shasum'], { encoding: 'utf-8' }).trim();
const DOTNET = execFileSync('sh', ['-c', 'command -v dotnet'], { encoding: 'utf-8' }).trim();
const PUBLISHED = {
    'Directory.Build.props':
        '<Project>\n  <PropertyGroup>\n    <RepositoryRoot>$(MSBuildThisFileDirectory)</RepositoryRoot>\n    <ArtifactsPath>$(RepositoryRoot).artifacts</ArtifactsPath>\n    <TargetFramework>net11.0</TargetFramework>\n    <RestorePackagesWithLockFile>true</RestorePackagesWithLockFile>\n  </PropertyGroup>\n</Project>\n',
    'Directory.Build.targets': `<Project>\n  <ItemGroup>\n    <PackageReference Remove="@(PackageReference)" />\n    <ProjectReference Include="$(MSBuildThisFileDirectory)roslyn/Rules/Rules.csproj" ReferenceOutputAssembly="false" Condition="'$(MSBuildProjectName)' != 'Rules'" />\n  </ItemGroup>\n</Project>\n`,
    'Directory.Packages.props': '<Project />\n',
    'global.json': '{}\n',
    'NuGet.config': '<configuration />\n',
    '.editorconfig': 'root = true\n',
    '.config/.globalconfig': 'is_global = true\n',
    '.config/ClangSharp.targets': '<Project />\n',
    'README.md': '# Analyzer fixture\n',
    'roslyn/Rules/Rules.csproj': LIBRARY,
    'roslyn/Rules/Shapes.cs': 'namespace Rules;\n\npublic static class Shapes;\n',
    'analyzer/MsbuildAnalyzer.csproj': readFileSync(fileURLToPath(new URL('analyzer/MsbuildAnalyzer.csproj', import.meta.resolve('@rasm/nx-dotnet/package.json'))), 'utf-8'),
    'analyzer/Program.cs': 'return 0;\n',
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const packaged = (files: Record.ReadonlyRecord<string, string>) =>
    Record.toEntries(files).forEach(([file, text]) => {
        mkdirSync(dirname(join(analyzerTemp.path, file)), { recursive: true });
        writeFileSync(join(analyzerTemp.path, file), text);
    });

const shasum = (workspace: Workspace, ...flags: readonly string[]) => spawnSync(...workspace.spawned(SHASUM, ['-a', '256', ...flags], { cwd: join(analyzerTemp.path, 'analyzer'), encoding: 'utf-8' }));

const reporting = ({ folder, report }: { readonly folder: string; readonly report: string }) => {
    const logged = vi.spyOn(console, 'warn').mockReturnValue(undefined);
    Workspace.replacePath(folder, { dotnet: `echo launched >> ${folder}/launches.log\nexec /bin/cat ${report}` });
    return { logged, launches: () => (existsSync(join(folder, 'launches.log')) ? readFileSync(join(folder, 'launches.log'), 'utf-8').trim().split('\n').length : 0) };
};

const warnings = (logged: MockInstance<typeof console.warn>) => logged.mock.calls.map((call) => call.join(' ')).filter((line) => line.includes('MsbuildAnalyzer'));

const predates = (files: readonly string[]) => refused(new RegExp(`MsbuildAnalyzer\\.dll: stale \\(changed ${files.map((file) => `\\S*/${RegExp.escape(file)}`).join(', ')}, rebuild dotnet publish \\S+/analyzer/MsbuildAnalyzer\\.csproj --output \\S+/analyzer/dist\\)$`, 'u'));

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = test
    .extend('removed', { scope: 'file', auto: true }, ({}, { onCleanup }) => {
        onCleanup(() => {
            analyzerTemp[Symbol.dispose]();
        });
    })
    .extend('emptied', { auto: true }, ({}, { onCleanup }) => {
        onCleanup(() => {
            readdirSync(analyzerTemp.path).forEach((entry) => {
                rmSync(join(analyzerTemp.path, entry), { recursive: true, force: true });
            });
        });
    });

describe('analyzer build', () => {
    it('infers no MSBuild project where the analyzer is absent and launches nothing, warning once with the command that builds it', async ({ workspace, analyzer, report }) => {
        vi.stubEnv('NX_DOTNET_REQUIRE_PROJECT_GRAPH', undefined);
        const { logged, launches } = reporting(analyzer);

        const graph = await workspace.write({ 'Workspace.slnx': '<Solution />\n', 'apps/App/App.csproj': LIBRARY, ...report({ 'apps/App/App.csproj': {} }) }).graph(plugin);

        expect([graph.nodes, launches(), warnings(logged).filter((line) => /MsbuildAnalyzer\.dll absent, dotnet publish \S+\/analyzer\/MsbuildAnalyzer\.csproj --output \S+\/analyzer\/dist builds it$/u.test(line)).length]).toStrictEqual([{}, 0, 1]);
    });

    it.for([
        { kind: 'source it was published with is gone', edited: {}, removed: ['analyzer/Catalog.cs'] },
        { kind: 'both sources changed after it was published', edited: { 'analyzer/Catalog.cs': 'namespace Edited;\n', 'analyzer/MsbuildAnalyzer.csproj': '<Project />\n' }, removed: [] },
    ])('refuses the graph naming exactly the sources shasum -c refuses and the command that rebuilds it, as $kind', async ({ edited, removed }, { workspace, analyzer, report }) => {
        reporting(analyzer);
        packaged({ 'analyzer/MsbuildAnalyzer.csproj': LIBRARY, 'analyzer/Catalog.cs': 'namespace MsbuildAnalyzer;\n', 'analyzer/dist/MsbuildAnalyzer.dll': 'built' });
        packaged({ 'analyzer/dist/MsbuildAnalyzer.sha256': shasum(workspace, 'MsbuildAnalyzer.csproj', 'Catalog.cs').stdout.replaceAll(/^\w+/gmu, (digest) => digest.toUpperCase()) });
        packaged(edited);
        removed.forEach((file) => rmSync(join(analyzerTemp.path, file)));
        const failed = [...shasum(workspace, '-c', 'dist/MsbuildAnalyzer.sha256').stdout.matchAll(/^(?<file>.+): FAILED/gmu)].map((match) => `analyzer/${match.groups?.['file']}`);

        const graph = workspace.write({ 'apps/App/App.csproj': LIBRARY, ...report({ 'apps/App/App.csproj': {} }) }).graph(plugin);

        await expect(graph).rejects.toSatisfy(predates(failed));
    });

    it('accepts unrelated files after a real dotnet publish and refuses edits to published analyzer inputs', async ({ workspace, analyzer, report }) => {
        const changed = ['analyzer/MsbuildAnalyzer.csproj', 'analyzer/Program.cs', 'analyzer/packages.lock.json', 'Directory.Build.props', 'Directory.Build.targets', 'Directory.Packages.props', 'global.json', 'NuGet.config', '.editorconfig', '.config/.globalconfig', '.config/ClangSharp.targets'];
        packaged(PUBLISHED);
        execFileSync(...workspace.spawned(DOTNET, ['publish', 'analyzer/MsbuildAnalyzer.csproj', '--output', 'analyzer/dist'], { cwd: analyzerTemp.path, stdio: 'inherit' }));
        ['README.md', 'roslyn/Rules/Shapes.cs'].forEach((file) => appendFileSync(join(analyzerTemp.path, file), '\n'));
        const { logged } = reporting(analyzer);

        const graph = await workspace.write({ 'apps/App/App.csproj': LIBRARY, ...report({ 'apps/App/App.csproj': {} }) }).graph(plugin);

        expect([Record.keys(graph.nodes), warnings(logged)]).toStrictEqual([['App'], []]);

        changed.forEach((file) => appendFileSync(join(analyzerTemp.path, file), '\n'));

        await expect(workspace.graph(plugin)).rejects.toSatisfy(predates(changed));
    });

    it('infers the reported projects where the published checksum file names a nested source as MSBuild writes it on Windows', async ({ workspace, analyzer, report }) => {
        packaged({ 'analyzer/MsbuildAnalyzer.csproj': LIBRARY, 'analyzer/Nested/Catalog.cs': 'namespace MsbuildAnalyzer;\n', 'analyzer/dist/MsbuildAnalyzer.dll': 'built' });
        const published = shasum(workspace, 'MsbuildAnalyzer.csproj', 'Nested/Catalog.cs').stdout;
        packaged({
            'analyzer/dist/MsbuildAnalyzer.sha256': published
                .replaceAll(/^\w+/gmu, (digest) => digest.toUpperCase())
                .replaceAll('/', '\\')
                .replaceAll('\n', '\r\n'),
        });
        reporting(analyzer);

        const graph = await workspace.write({ 'apps/App/App.csproj': LIBRARY, ...report({ 'apps/App/App.csproj': {} }) }).graph(plugin);

        expect(Record.keys(graph.nodes)).toStrictEqual(['App']);
    });
});
