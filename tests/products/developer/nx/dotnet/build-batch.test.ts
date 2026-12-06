import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { execute } from '@rasm/nx-dotnet/executors/build';
import { execute as format } from '@rasm/nx-dotnet/executors/format';
import { replacePath, taskTimes, taskGraph } from '@rasm/testing/nx';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { it } from '#/analyzer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEBUG = ['build', '--configuration', 'Debug'] as const;
const FORMATTED = { nodes: { a: { name: 'a', type: 'lib', data: { root: 'a' } }, app: { name: 'app', type: 'app', data: { root: 'nested/app' } } }, dependencies: {} } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const project = (references: readonly string[]) => `<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n  </PropertyGroup>\n  <ItemGroup>\n${references.map((reference) => `    <ProjectReference Include="${reference}" />\n`).join('')}  </ItemGroup>\n</Project>\n`;

const declared = (dependencies: Record.ReadonlyRecord<string, readonly string[]>) =>
    Record.mapEntries(dependencies, (implicitDependencies, name) => [`${name}/project.json`, JSON.stringify({ name, implicitDependencies, targets: { 'build--dotnet': { executor: '@rasm/nx-dotnet:build', dependsOn: ['^build--dotnet'] } } })]);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('one MSBuild run per batch', () => {
    it('fails only the project compiling a warning in another project root', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'lib/lib.csproj': project([]),
                'bad/bad.csproj': project([]).replace('</ItemGroup>', '<Compile Include="../shared/Linked.cs" Link="Linked.cs" /></ItemGroup>'),
                'shared/Linked.cs': '#warning diagnostic from linked compilation\n',
                ...declared({ lib: [], bad: [] }),
            })
            .graph({});

        const ran = await Array.fromAsync(execute(taskGraph(graph, ['lib', 'bad'], ['build--dotnet']), { 'lib:build--dotnet': { project: 'lib/lib.csproj', command: DEBUG }, 'bad:build--dotnet': { project: 'bad/bad.csproj', command: DEBUG } }, {}, workspace.context(graph, 'bad', 'build--dotnet')));

        expect(Record.fromIterableWith(ran, ({ task, result }) => [task, result] as const)).toMatchObject({
            'lib:build--dotnet': { success: true, terminalOutput: '' },
            'bad:build--dotnet': { success: false, terminalOutput: expect.stringMatching(/Linked\.cs\(1,\d+\): (?:warning|error) CS1030: .*diagnostic from linked compilation/u) as unknown },
        });
    });

    it('reports each project from the binary log of the run, a failing one with its own compiler errors alone', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'lib/lib.csproj': project([]),
                'lib/Shapes.cs': 'namespace Lib;\n\npublic static class Shapes;\n',
                'app/app.csproj': project(['../lib/lib.csproj']),
                'app/Views.cs': 'namespace App;\n\npublic static class Views;\n',
                'bad/bad.csproj': project([]),
                'bad/Broken.cs': 'namespace Bad;\n\npublic static class Broken { public static int Value => Missing; }\n',
                ...declared({ lib: [], app: ['lib'], bad: [] }),
            })
            .graph({});

        const ran = await Array.fromAsync(
            execute(
                taskGraph(graph, ['lib', 'app', 'bad'], ['build--dotnet']),
                { 'lib:build--dotnet': { project: 'lib/lib.csproj', command: DEBUG }, 'app:build--dotnet': { project: 'app/app.csproj', command: DEBUG }, 'bad:build--dotnet': { project: 'bad/bad.csproj', command: DEBUG } },
                {},
                workspace.context(graph, 'app', 'build--dotnet'),
            ),
        );

        expect(Record.fromIterableWith(ran, ({ task, result: { success, terminalOutput } }) => [task, { success, errors: terminalOutput.match(/\w+\.cs\(\d+,\d+\): error CS\d+/gu) ?? [] }] as const)).toStrictEqual({
            'lib:build--dotnet': { success: true, errors: [] },
            'app:build--dotnet': { success: true, errors: [] },
            'bad:build--dotnet': { success: false, errors: ['Broken.cs(3,57): error CS0103'] },
        });
    });

    it('fails every project of a run whose restore fails, as no project of it reaches the target the run names', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'lib/lib.csproj': project([]),
                'lib/Shapes.cs': 'namespace Lib;\n\npublic static class Shapes;\n',
                'app/app.csproj': project(['../lib/lib.csproj']).replace('</PropertyGroup>', '  <RestorePackagesWithLockFile>true</RestorePackagesWithLockFile>\n    <RestoreLockedMode>true</RestoreLockedMode>\n  </PropertyGroup>'),
                'app/packages.lock.json': JSON.stringify({ version: 2, dependencies: { 'net10.0': {} } }),
                'app/Views.cs': 'namespace App;\n\npublic static class Views;\n',
                ...declared({ lib: [], app: ['lib'] }),
            })
            .graph({});

        const ran = await Array.fromAsync(execute(taskGraph(graph, ['lib', 'app'], ['build--dotnet']), { 'lib:build--dotnet': { project: 'lib/lib.csproj', command: DEBUG }, 'app:build--dotnet': { project: 'app/app.csproj', command: DEBUG } }, {}, workspace.context(graph, 'app', 'build--dotnet')));

        expect(Record.fromIterableWith(ran, ({ task, result: { success, terminalOutput } }) => [task, { success, refused: /error NU1004/u.test(terminalOutput) }] as const)).toStrictEqual({
            'lib:build--dotnet': { success: false, refused: true },
            'app:build--dotnet': { success: false, refused: true },
        });
    });

    it('fails with the refusal of MSBuild where a forwarded switch ends the run before its binary log', async ({ workspace }) => {
        const graph = await workspace.write({ 'lib/lib.csproj': project([]), ...declared({ lib: [] }) }).graph({});

        await expect(Array.fromAsync(execute({ project: 'lib/lib.csproj', command: DEBUG, __unparsed__: ['--unknown'] }, workspace.context(graph, 'lib', 'build--dotnet')))).rejects.toThrow(/error MSB1001: .*\n.*--unknown/su);
    });

    it('stamps each project with its own span from the binary log of the run, the referenced project ending before its referrer', async ({ workspace }) => {
        const graph = await workspace.write({ 'lib/lib.csproj': project([]), 'lib/Shapes.cs': 'namespace Lib;\n\npublic static class Shapes;\n', 'app/app.csproj': project(['../lib/lib.csproj']), 'app/Views.cs': 'namespace App;\n\npublic static class Views;\n', ...declared({ lib: [], app: ['lib'] }) }).graph({});
        const before = vi.getRealSystemTime();

        const ran = Record.fromIterableWith(
            await Array.fromAsync(execute(taskGraph(graph, ['lib', 'app'], ['build--dotnet']), { 'lib:build--dotnet': { project: 'lib/lib.csproj', command: DEBUG }, 'app:build--dotnet': { project: 'app/app.csproj', command: DEBUG } }, {}, workspace.context(graph, 'app', 'build--dotnet'))),
            ({ task, result }) => [task, result] as const,
        );

        const after = vi.getRealSystemTime();

        expect(ran).toStrictEqual({ 'lib:build--dotnet': taskTimes(before, after), 'app:build--dotnet': taskTimes(before, after) });
        expect((ran['app:build--dotnet']?.endTime ?? 0) - (ran['lib:build--dotnet']?.endTime ?? 0)).toBeGreaterThan(0);
    });
});

describe('format project', () => {
    const style = [['format', 'style', '--verify-no-changes']] as const;
    const accessibility = 'root = true\n\n[*.cs]\ndotnet_style_require_accessibility_modifiers = always\ndotnet_diagnostic.IDE0040.severity = warning\n';
    const dependency = 'namespace Nested;\n\nstatic class Dependency;\n';
    const linkedProject = (source: string) => ({
        '.editorconfig': accessibility,
        'a/a.csproj': project(['nested/nested.csproj']).replace('</ItemGroup>', '<Compile Remove="nested/**" /><Compile Include="../shared/Linked.cs" Link="Linked.cs" /></ItemGroup>'),
        'a/nested/nested.csproj': project([]),
        'a/nested/Dependency.cs': dependency,
        'shared/Linked.cs': source,
    });

    it('rejects an implicit out type in a nested project without editing the source', async ({ workspace }) => {
        const source = 'namespace App;\n\ninternal static class Values { internal static int Value => int.TryParse("1", out var value) ? value : 0; }\n';
        workspace.write({
            '.editorconfig': 'root = true\n\n[*.cs]\ncsharp_style_var_elsewhere = false\ndotnet_diagnostic.IDE0008.severity = warning\n',
            'nested/app/app.csproj': project([]),
            'nested/app/Values.cs': source,
        });

        await expect(format({ project: 'nested/app/app.csproj', commands: style }, workspace.context(FORMATTED, 'app', 'format--dotnet'))).rejects.toThrow(/Values\.cs\(3,\d+\): \w+ IDE0008/u);

        expect(readFileSync(join(workspace.root, 'nested/app/Values.cs'), 'utf-8')).toBe(source);
    });

    it.for([
        { linked: 'static class Linked;', settled: 'rejected' },
        { linked: 'internal static class Linked;', settled: 'fulfilled' },
    ])('checks the linked source $linked and ignores a nested referenced project', async ({ linked, settled }, { workspace }) => {
        const source = `namespace Shared;\n\n${linked}\n`;
        workspace.write(linkedProject(source));

        const [{ status }] = await Promise.allSettled([format({ project: 'a/a.csproj', commands: style }, workspace.context(FORMATTED, 'a', 'format--dotnet'))]);

        expect([status, readFileSync(join(workspace.root, 'shared/Linked.cs'), 'utf-8'), readFileSync(join(workspace.root, 'a/nested/Dependency.cs'), 'utf-8')]).toStrictEqual([settled, source, dependency]);
    });

    it('fixes linked source without editing a nested referenced project', async ({ workspace }) => {
        workspace.write(linkedProject('namespace Shared;\n\nstatic class Linked;\n'));

        const result = await format({ project: 'a/a.csproj', commands: [['format', 'style']] }, workspace.context(FORMATTED, 'a', 'format--dotnet'));

        expect([result, readFileSync(join(workspace.root, 'shared/Linked.cs'), 'utf-8'), readFileSync(join(workspace.root, 'a/nested/Dependency.cs'), 'utf-8')]).toStrictEqual([{ success: true }, 'namespace Shared;\n\ninternal static class Linked;\n', dependency]);
    });

    it('checks source compiled only by the second target framework unless the run selects the first', async ({ workspace }) => {
        workspace.write({
            '.editorconfig': accessibility,
            'a/a.csproj': '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFrameworks>net10.0;net11.0</TargetFrameworks><EnableDefaultCompileItems>false</EnableDefaultCompileItems></PropertyGroup><ItemGroup><Compile Include="$(TargetFramework).cs" /></ItemGroup></Project>\n',
            'a/net10.0.cs': 'namespace A;\n\ninternal static class ForTen;\n',
            'a/net11.0.cs': 'namespace A;\n\nstatic class ForEleven;\n',
        });
        const options = { project: 'a/a.csproj', commands: style, frameworks: ['net10.0', 'net11.0'] };

        await expect(format(options, workspace.context(FORMATTED, 'a', 'format--dotnet'))).rejects.toThrow(/net11\.0\.cs\(3,\d+\): \w+ IDE0040/u);
        await expect(format({ ...options, frameworks: ['net10.0'] }, workspace.context(FORMATTED, 'a', 'format--dotnet'))).resolves.toStrictEqual({ success: true });
    });
});

describe('batch order', () => {
    it('runs a batch only after the batches holding the tasks it depends on, in as many runs as the order needs', async ({ workspace, scratch }) => {
        const folder = scratch('dotnet-batches-');
        const graph = await workspace.write(declared({ a: ['b'], b: ['c'], c: [], d: [] })).graph({});
        replacePath(folder, { dotnet: `[ "$2" = results ] && exec /usr/bin/printf '{"projects":{},"batchErrors":""}'\necho $(/usr/bin/sed 's#.*/##' "\${2%/*}/projects") >> ${folder}/runs.log` });

        await Array.fromAsync(
            execute(
                taskGraph(graph, ['c', 'b', 'a', 'd'], ['build--dotnet']),
                {
                    'a:build--dotnet': { project: 'a/a.csproj', command: DEBUG },
                    'b:build--dotnet': { project: 'b/b.csproj', command: ['build', '--configuration', 'Release'] },
                    'c:build--dotnet': { project: 'c/c.csproj', command: DEBUG },
                    'd:build--dotnet': { project: 'd/d.csproj', command: DEBUG },
                },
                {},
                workspace.context(graph, 'a', 'build--dotnet'),
            ),
        );

        expect(readFileSync(join(folder, 'runs.log'), 'utf-8')).toBe('c.csproj d.csproj\nb.csproj\na.csproj\n');
    });
});
