import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-dotnet';
import { runCommands } from '@rasm/nx/executors/run/executor';
import { describe, expect } from 'vitest';
import { test } from '#/analyzer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ACCESSIBILITY = 'root = true\n\n[*.cs]\ndotnet_style_require_accessibility_modifiers = always\ndotnet_diagnostic.IDE0040.severity = warning\n';
const DEPENDENCY = 'namespace Nested;\n\nstatic class Dependency;\n';

// --- [OPERATIONS] ----------------------------------------------------------------------

const project = (references: readonly string[]) => `<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n  </PropertyGroup>\n  <ItemGroup>\n${references.map((reference) => `    <ProjectReference Include="${reference}" />\n`).join('')}  </ItemGroup>\n</Project>\n`;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('format project', () => {
    test('rejects an implicit out type in a nested project without editing the source', async ({ workspace }) => {
        const source = 'namespace App;\n\ninternal static class Values { internal static int Value => int.TryParse("1", out var value) ? value : 0; }\n';
        const graph = await workspace
            .write({
                '.editorconfig': 'root = true\n\n[*.cs]\ncsharp_style_var_elsewhere = false\ndotnet_diagnostic.IDE0008.severity = warning\n',
                'nested/app/app.csproj': project([]),
                'nested/app/Values.cs': source,
            })
            .graph(plugin);

        await expect(workspace.execute(runCommands, { graph, project: 'app', target: 'check' })).rejects.toThrow(/exited 2/u);

        expect(readFileSync(join(workspace.root, 'nested/app/Values.cs'), 'utf-8')).toBe(source);
    });

    test('checks, fixes, and re-checks linked source without editing a nested referenced project while preparing formatTempDir', async ({ workspace }) => {
        const unformatted = 'namespace Shared;\n\nstatic class Linked;\n';
        const formatted = 'namespace Shared;\n\ninternal static class Linked;\n';
        const graph = await workspace
            .write({
                '.editorconfig': ACCESSIBILITY,
                'a/a.csproj': project(['nested/nested.csproj']).replace('</ItemGroup>', '<Compile Remove="nested/**" /><Compile Include="../shared/Linked.cs" Link="Linked.cs" /></ItemGroup>'),
                'a/nested/nested.csproj': project([]),
                'a/nested/Dependency.cs': DEPENDENCY,
                'shared/Linked.cs': unformatted,
            })
            .graph(plugin, { formatTempDir: '.cache/dotnet-format' });

        await expect(workspace.execute(runCommands, { graph, project: 'a', target: 'check' })).rejects.toThrow(/exited 2/u);

        const untouchedAfterCheck = readFileSync(join(workspace.root, 'shared/Linked.cs'), 'utf-8');

        const fixed = await workspace.execute(runCommands, { graph, project: 'a', target: 'fix' });
        const checkedAfterFix = await workspace.execute(runCommands, { graph, project: 'a', target: 'check' });

        expect({
            untouchedAfterCheck,
            fixed,
            checkedAfterFix,
            tempDirCreated: existsSync(join(workspace.root, '.cache/dotnet-format')),
            linked: readFileSync(join(workspace.root, 'shared/Linked.cs'), 'utf-8'),
            nested: readFileSync(join(workspace.root, 'a/nested/Dependency.cs'), 'utf-8'),
        }).toStrictEqual({
            untouchedAfterCheck: unformatted,
            fixed: { success: true },
            checkedAfterFix: { success: true },
            tempDirCreated: true,
            linked: formatted,
            nested: DEPENDENCY,
        });
    });

    test('checks source compiled only by the second target framework for multi-targeted projects', async ({ workspace }) => {
        const graph = await workspace
            .write({
                '.editorconfig': ACCESSIBILITY,
                'a/a.csproj': '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFrameworks>net10.0;net11.0</TargetFrameworks><EnableDefaultCompileItems>false</EnableDefaultCompileItems></PropertyGroup><ItemGroup><Compile Include="$(TargetFramework).cs" /></ItemGroup></Project>\n',
                'a/net10.0.cs': 'namespace A;\n\ninternal static class ForTen;\n',
                'a/net11.0.cs': 'namespace A;\n\nstatic class ForEleven;\n',
            })
            .graph(plugin);

        await expect(workspace.execute(runCommands, { graph, project: 'a', target: 'check' })).rejects.toThrow(/exited 2/u);
        await expect(runCommands({ commands: [['dotnet', 'format', 'style', '--verify-no-changes', 'a/a.csproj', '--framework', 'net10.0']] }, workspace.context({ graph, project: 'a', target: 'check' }))).resolves.toStrictEqual({ success: true });
    });
});
