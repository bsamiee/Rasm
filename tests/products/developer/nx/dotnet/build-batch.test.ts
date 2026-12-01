import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import type { ExecutorContext, TaskGraph } from '@nx/devkit';
import { batch } from '@rasm/nx-dotnet/executors/build';
import { batch as formatted } from '@rasm/nx-dotnet/executors/format';
import { pathed, spanned } from '@rasm/testing/nx';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { it } from '#/analyzer';

// --- [OPERATIONS] ----------------------------------------------------------------------

const project = (references: readonly string[]) => `<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n  </PropertyGroup>\n  <ItemGroup>\n${references.map((reference) => `    <ProjectReference Include="${reference}" />\n`).join('')}  </ItemGroup>\n</Project>\n`;

const graphed = (dependencies: Record.ReadonlyRecord<string, readonly string[]>): TaskGraph => ({
    tasks: Record.mapEntries(dependencies, (_, name) => [`${name}:build--dotnet`, { id: `${name}:build--dotnet`, target: { project: name, target: 'build--dotnet' }, outputs: [], overrides: {}, projectRoot: name, parallelism: false, cache: false }]),
    dependencies: Record.mapEntries(dependencies, (held, name) => [`${name}:build--dotnet`, held.map((each) => ({ id: `${each}:build--dotnet` }))]),
    continuousDependencies: {},
    roots: [],
});

const context = (root: string): ExecutorContext => ({ root, cwd: root, isVerbose: false, projectsConfigurations: { version: 2, projects: {} }, nxJsonConfiguration: {}, projectGraph: { nodes: {}, dependencies: {} } });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('one MSBuild run per batch', () => {
    it('reports each project from the binary log of the run, a failing one with its own compiler errors alone', async ({ workspace }) => {
        workspace.write({
            'lib/lib.csproj': project([]),
            'lib/Shapes.cs': 'namespace Lib;\n\npublic static class Shapes;\n',
            'app/app.csproj': project(['../lib/lib.csproj']),
            'app/Views.cs': 'namespace App;\n\npublic static class Views;\n',
            'bad/bad.csproj': project([]),
            'bad/Broken.cs': 'namespace Bad;\n\npublic static class Broken { public static int Value => Missing; }\n',
        });
        const debug = ['build', '--configuration', 'Debug'] as const;

        const ran = await Array.fromAsync(
            batch(graphed({ lib: [], app: ['lib'], bad: [] }), { 'lib:build--dotnet': { project: 'lib/lib.csproj', command: debug }, 'app:build--dotnet': { project: 'app/app.csproj', command: debug }, 'bad:build--dotnet': { project: 'bad/bad.csproj', command: debug } }, {}, context(workspace.root)),
        );

        expect(Record.fromIterableWith(ran, ({ task, result: { success, terminalOutput } }) => [task, { success, errors: terminalOutput.match(/\w+\.cs\(\d+,\d+\): error CS\d+/gu) ?? [] }] as const)).toStrictEqual({
            'lib:build--dotnet': { success: true, errors: [] },
            'app:build--dotnet': { success: true, errors: [] },
            'bad:build--dotnet': { success: false, errors: ['Broken.cs(3,57): error CS0103'] },
        });
    });

    it('fails every project of a run whose restore fails, as no project of it reaches the target the run names', async ({ workspace }) => {
        workspace.write({
            'lib/lib.csproj': project([]),
            'lib/Shapes.cs': 'namespace Lib;\n\npublic static class Shapes;\n',
            'app/app.csproj': project(['../lib/lib.csproj']).replace('</PropertyGroup>', '  <RestorePackagesWithLockFile>true</RestorePackagesWithLockFile>\n    <RestoreLockedMode>true</RestoreLockedMode>\n  </PropertyGroup>'),
            'app/packages.lock.json': JSON.stringify({ version: 2, dependencies: { 'net10.0': {} } }),
            'app/Views.cs': 'namespace App;\n\npublic static class Views;\n',
        });
        const debug = ['build', '--configuration', 'Debug'] as const;

        const ran = await Array.fromAsync(batch(graphed({ lib: [], app: ['lib'] }), { 'lib:build--dotnet': { project: 'lib/lib.csproj', command: debug }, 'app:build--dotnet': { project: 'app/app.csproj', command: debug } }, {}, context(workspace.root)));

        expect(Record.fromIterableWith(ran, ({ task, result: { success, terminalOutput } }) => [task, { success, refused: /error NU1004/u.test(terminalOutput) }] as const)).toStrictEqual({
            'lib:build--dotnet': { success: false, refused: true },
            'app:build--dotnet': { success: false, refused: true },
        });
    });

    it('stamps each project with its own span from the binary log of the run, the referenced project ending before its referrer', async ({ workspace }) => {
        workspace.write({ 'lib/lib.csproj': project([]), 'lib/Shapes.cs': 'namespace Lib;\n\npublic static class Shapes;\n', 'app/app.csproj': project(['../lib/lib.csproj']), 'app/Views.cs': 'namespace App;\n\npublic static class Views;\n' });
        const debug = ['build', '--configuration', 'Debug'] as const;
        const before = vi.getRealSystemTime();

        const ran = Record.fromIterableWith(
            await Array.fromAsync(batch(graphed({ lib: [], app: ['lib'] }), { 'lib:build--dotnet': { project: 'lib/lib.csproj', command: debug }, 'app:build--dotnet': { project: 'app/app.csproj', command: debug } }, {}, context(workspace.root))),
            ({ task, result }) => [task, result] as const,
        );

        const after = vi.getRealSystemTime();
        expect(ran).toStrictEqual({ 'lib:build--dotnet': spanned(before, after), 'app:build--dotnet': spanned(before, after) });
        expect((ran['app:build--dotnet']?.endTime ?? 0) - (ran['lib:build--dotnet']?.endTime ?? 0)).toBeGreaterThan(0);
    });
});

describe('format batch', () => {
    it('stamps every project of one dotnet format run with the span of that run, inside the batch', async ({ workspace, scratch }) => {
        const folder = scratch('dotnet-format-');
        pathed(folder, { dotnet: '/bin/sleep 0.2' });
        const before = vi.getRealSystemTime();

        const ran = await Array.fromAsync(formatted(graphed({ a: [], b: [] }), { 'a:build--dotnet': { project: 'a/a.csproj', commands: [['format', 'style', '--verify-no-changes']] }, 'b:build--dotnet': { project: 'b/b.csproj', commands: [['format', 'style', '--verify-no-changes']] } }, {}, context(workspace.root)));

        const after = vi.getRealSystemTime();
        const [first] = ran;
        expect(ran).toStrictEqual([
            { task: 'a:build--dotnet', result: spanned(before, after) },
            { task: 'b:build--dotnet', result: { ...first?.result } },
        ]);
    });

    it('checks the files of the batched projects alone, leaving a project they reference outside the batch to its own task', async ({ workspace }) => {
        workspace.write({
            '.editorconfig': 'root = true\n\n[*.cs]\ndotnet_style_require_accessibility_modifiers = always\ndotnet_diagnostic.IDE0040.severity = warning\n',
            'lib/lib.csproj': project([]),
            'lib/Shapes.cs': 'namespace Lib;\n\nstatic class Shapes;\n',
            'a/a.csproj': project(['../lib/lib.csproj']),
            'a/Views.cs': 'namespace A;\n\ninternal static class Views;\n',
            'b/b.csproj': project([]),
            'b/Cells.cs': 'namespace B;\n\ninternal static class Cells;\n',
        });
        const style = [['format', 'style', '--verify-no-changes']] as const;

        const ran = await Array.fromAsync(formatted(graphed({ a: [], b: [] }), { 'a:build--dotnet': { project: 'a/a.csproj', commands: style }, 'b:build--dotnet': { project: 'b/b.csproj', commands: style } }, {}, context(workspace.root)));

        expect(Record.fromIterableWith(ran, ({ task, result: { success } }) => [task, success] as const)).toStrictEqual({ 'a:build--dotnet': true, 'b:build--dotnet': true });
    });
});

describe('batch order', () => {
    it('runs a batch only after the batches holding the tasks it depends on, in as many runs as the order needs', async ({ workspace, scratch }) => {
        const folder = scratch('dotnet-batches-');
        pathed(folder, { dotnet: `[ "$2" = results ] && exec /usr/bin/printf '{}'\n/usr/bin/grep -o 'ProjectReference Include="[^"]*/[a-z]*\\.csproj"' "$2" | /usr/bin/sed 's#.*/\\([a-z]*\\)\\.csproj"#\\1#' | /usr/bin/paste -sd, - >> ${folder}/runs.log` });

        await Array.fromAsync(
            batch(
                graphed({ a: ['b'], b: ['c'], c: [] }),
                { 'a:build--dotnet': { project: 'a/a.csproj', command: ['build', '--configuration', 'Debug'] }, 'b:build--dotnet': { project: 'b/b.csproj', command: ['build', '--configuration', 'Release'] }, 'c:build--dotnet': { project: 'c/c.csproj', command: ['build', '--configuration', 'Debug'] } },
                {},
                context(workspace.root),
            ),
        );

        expect(readFileSync(join(folder, 'runs.log'), 'utf-8')).toBe('c\nb\na\n');
    });

    it('fails every task of a cycle between batches naming the tasks, and runs nothing', async ({ workspace, scratch }) => {
        const folder = scratch('dotnet-batches-');
        pathed(folder, { dotnet: `printf '%s\\n' "$*" >> ${folder}/runs.log` });

        const ran = await Array.fromAsync(batch(graphed({ a: ['b'], b: ['a'] }), { 'a:build--dotnet': { project: 'a/a.csproj', command: ['build', '--configuration', 'Debug'] }, 'b:build--dotnet': { project: 'b/b.csproj', command: ['build', '--configuration', 'Release'] } }, {}, context(workspace.root)));

        expect([ran.map(({ task, result: { success, terminalOutput } }) => [task, success, terminalOutput.startsWith('Task cycle among a:build--dotnet, b:build--dotnet, ')]), existsSync(join(folder, 'runs.log'))]).toStrictEqual([
            [
                ['a:build--dotnet', false, true],
                ['b:build--dotnet', false, true],
            ],
            false,
        ]);
    });
});
