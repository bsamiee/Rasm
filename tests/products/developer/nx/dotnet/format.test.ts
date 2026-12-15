import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-dotnet';
import { build } from '@rasm/nx-dotnet/executors/build/executor';
import { runCommands } from '@rasm/nx/executors/run/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { vitestConfig } from '@rasm/testing/vitest';
import { Schema } from 'effect';
import { describe, expect } from 'vitest';
import { test } from '#/analyzer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ACCESSIBILITY = 'root = true\n\n[*.cs]\ndotnet_style_require_accessibility_modifiers = always\ndotnet_diagnostic.IDE0040.severity = warning\n';
const DEPENDENCY = 'namespace Nested;\n\nstatic class Dependency;\n';
const FRAMEWORKS = ['net10.0', 'net11.0'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Commands = Schema.Struct({ commands: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const style = (file: string, framework: string) => ['dotnet', 'format', 'style', '--verify-no-changes', '--no-restore', file, '--framework', framework];
const mode = (configuration: string) => ({ configuration, packed: '', outputs: [], published: [], documents: [], testFrameworks: [] });
const project = (references: readonly string[]) => `<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n  </PropertyGroup>\n  <ItemGroup>\n${references.map((reference) => `    <ProjectReference Include="${reference}" />\n`).join('')}  </ItemGroup>\n</Project>\n`;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('format project', { timeout: vitestConfig.long.testTimeout }, () => {
    test('reports unused imports and implicit locals through the build that check depends on, and lets fix run on a failing project', async ({ workspace }) => {
        const graph = await workspace
            .write({
                '.editorconfig': 'root = true\n\n[*.cs]\ndotnet_diagnostic.IDE0005.severity = error\ndotnet_diagnostic.IDE0008.severity = error\n',
                'Directory.Build.props': '<Project><PropertyGroup><EnforceCodeStyleInBuild>true</EnforceCodeStyleInBuild><GenerateDocumentationFile>true</GenerateDocumentationFile></PropertyGroup></Project>',
                'a/a.csproj': project([]),
                'a/Imports.cs': 'using System.IO;\n\nnamespace A;\n\ninternal static class Example { internal static int Read() { var number = 1; return number; } }\n',
            })
            .graph(plugin);
        const tasks = (target: string) => Object.keys(Workspace.taskGraph({ graph, projects: ['a'], targets: [target] }).tasks);
        const compile = () => workspace.execute(build, { graph, project: 'a', target: 'build' }).then(({ result }) => result);
        const before = await compile();

        await workspace.execute(runCommands, { graph, project: 'a', target: 'fix' });

        expect(tasks('check').toSorted()).toStrictEqual(['a:build', 'a:check']);
        expect(tasks('fix')).not.toContain('a:build');
        expect(before.success).toBe(false);
        expect(before.terminalOutput).toContain('IDE0005');
        expect(before.terminalOutput).toContain('IDE0008');
        await expect(compile()).resolves.toMatchObject({ success: true });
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
        await workspace.execute(build, { graph, project: 'a', target: 'build' });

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
                'a/a.csproj': `<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFrameworks>${FRAMEWORKS.join(';')}</TargetFrameworks><EnableDefaultCompileItems>false</EnableDefaultCompileItems></PropertyGroup><ItemGroup><Compile Include="$(TargetFramework).cs" /></ItemGroup></Project>\n`,
                'a/net10.0.cs': 'namespace A;\n\ninternal static class ForTen;\n',
                'a/net11.0.cs': 'namespace A;\n\nstatic class ForEleven;\n',
            })
            .graph(plugin);
        const { commands } = Schema.decodeUnknownSync(Commands)(graph.nodes['a']?.data.targets?.['check']?.options);
        await workspace.execute(build, { graph, project: 'a', target: 'build' });

        expect(commands).toStrictEqual(FRAMEWORKS.map((framework) => style('a/a.csproj', framework)));
        await expect(workspace.execute(runCommands, { graph, project: 'a', target: 'check' })).rejects.toThrow(/exited 2/u);
        await expect(runCommands({ commands: commands.filter((command) => command.includes('net10.0')) }, workspace.context({ graph, project: 'a', target: 'check' }))).resolves.toStrictEqual({ success: true });
    });

    test('runs dotnet format style per target framework, then each NxCheckTarget, in one configuration per declared mode', async ({ workspace, report }) => {
        const file = 'a/a.csproj';
        const graph = await workspace.write({ [file]: '<Project Sdk="Microsoft.NET.Sdk" />\n', ...report({ [file]: { frameworks: FRAMEWORKS, checks: ['ValidatePackage'], declared: [mode('Debug'), mode('Release')] } }) }).graph(plugin);
        const commands = (configuration: string) => [...FRAMEWORKS.map((framework) => style(file, framework)), ['dotnet', 'msbuild', file, '-t:ValidatePackage', `-p:Configuration=${configuration}`]];

        expect(graph.nodes['a']?.data.targets?.['check']).toMatchObject({
            executor: '@rasm/nx:run',
            dependsOn: ['build'],
            options: { commands: commands('Debug') },
            configurations: { debug: { commands: commands('Debug') }, release: { commands: commands('Release') } },
        });
    });
});
