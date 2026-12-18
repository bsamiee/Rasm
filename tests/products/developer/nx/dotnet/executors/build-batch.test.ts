import { readFileSync } from 'node:fs';
import { basename, join } from 'node:path';
import { build } from '@rasm/nx-dotnet/executors/build/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Formatter, Record, Schema, String } from 'effect';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { describe, expect, vi } from 'vitest';
import { test } from '#/analyzer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEBUG = ['build', '--configuration', 'Debug'] as const;
const BUILD_CHECK = {
    '.editorconfig': [
        'root = true',
        '[*]',
        ...readFileSync(join(import.meta.dirname, '../../../../../..', '.editorconfig'), 'utf-8')
            .split('\n')
            .filter((row) => /^build_check\.\w+\.severity\s*=\s*none\b/v.test(row)),
    ].join('\n'),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const project = (references: readonly string[]) => `<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n  </PropertyGroup>\n  <ItemGroup>\n${references.map((reference) => `    <ProjectReference Include="${reference}" />\n`).join('')}  </ItemGroup>\n</Project>\n`;

const declared = (dependencies: Record.ReadonlyRecord<string, readonly string[]>) => ({
    ...BUILD_CHECK,
    ...Record.mapEntries(dependencies, (implicitDependencies, name) => [`${name}/project.json`, Formatter.formatJson({ name, implicitDependencies, targets: { build: { executor: '@rasm/nx-dotnet:build', dependsOn: ['^build'] } } })]),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('one MSBuild run per batch', () => {
    test('fails only the project compiling a warning in another project root', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'lib/lib.csproj': project([]),
                'bad/bad.csproj': project([]).replace('</PropertyGroup>', '<TreatWarningsAsErrors>true</TreatWarningsAsErrors></PropertyGroup>').replace('</ItemGroup>', '<Compile Include="../shared/Linked.cs" Link="Linked.cs" /></ItemGroup>'),
                'shared/Linked.cs': '#warning diagnostic from linked compilation\n',
                ...declared({ lib: [], bad: [] }),
            })
            .graph({});

        const ran = await Array.fromAsync(build(createTaskGraph(graph, {}, ['lib', 'bad'], ['build'], undefined, {}), { 'lib:build': { project: 'lib/lib.csproj', command: DEBUG }, 'bad:build': { project: 'bad/bad.csproj', command: DEBUG } }, {}, workspace.context({ graph, project: 'bad', target: 'build' })));

        const terminalOutput: unknown = expect.stringMatching(/Linked\.cs\(1,\d+\): (?:error|warning) CS1030: .*diagnostic from linked compilation/v);

        expect(Record.fromIterableWith(ran, ({ task, result }) => [task, result] as const)).toMatchObject({ 'lib:build': { success: true, terminalOutput: '' }, 'bad:build': { success: false, terminalOutput } });
    });

    test('reports each project from binary log of run, failing one with its own compiler errors only', async ({ workspace }) => {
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
            build(
                createTaskGraph(graph, {}, ['lib', 'app', 'bad'], ['build'], undefined, {}),
                { 'lib:build': { project: 'lib/lib.csproj', command: DEBUG }, 'app:build': { project: 'app/app.csproj', command: DEBUG }, 'bad:build': { project: 'bad/bad.csproj', command: DEBUG } },
                {},
                workspace.context({ graph, project: 'app', target: 'build' }),
            ),
        );

        const missingName: unknown = expect.stringMatching(/^Broken\.cs\(3,57\): error CS0103: /v);

        expect(
            Record.fromIterableWith(
                ran,
                ({ task, result: { success, terminalOutput } }) =>
                    [
                        task,
                        {
                            success,
                            lines: Iterator.from(String.linesIterator(terminalOutput))
                                .map((line) => basename(line))
                                .toArray(),
                        },
                    ] as const,
            ),
        ).toStrictEqual({ 'lib:build': { success: true, lines: [] }, 'app:build': { success: true, lines: [] }, 'bad:build': { success: false, lines: [missingName] } });
    });

    test('fails every project of a run whose restore fails, as no project of it reaches the target the run names', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'lib/lib.csproj': project([]),
                'lib/Shapes.cs': 'namespace Lib;\n\npublic static class Shapes;\n',
                'app/app.csproj': project(['../lib/lib.csproj']).replace('</PropertyGroup>', '  <RestorePackagesWithLockFile>true</RestorePackagesWithLockFile>\n    <RestoreLockedMode>true</RestoreLockedMode>\n  </PropertyGroup>'),
                'app/packages.lock.json': Formatter.formatJson({ version: 2, dependencies: { 'net10.0': {} } }),
                'app/Views.cs': 'namespace App;\n\npublic static class Views;\n',
                ...declared({ lib: [], app: ['lib'] }),
            })
            .graph({});

        const ran = await Array.fromAsync(build(createTaskGraph(graph, {}, ['lib', 'app'], ['build'], undefined, {}), { 'lib:build': { project: 'lib/lib.csproj', command: DEBUG }, 'app:build': { project: 'app/app.csproj', command: DEBUG } }, {}, workspace.context({ graph, project: 'app', target: 'build' })));

        expect(Record.fromIterableWith(ran, ({ task, result: { success, terminalOutput } }) => [task, { success, refused: /error NU1004/v.test(terminalOutput) }] as const)).toStrictEqual({ 'lib:build': { success: false, refused: true }, 'app:build': { success: false, refused: true } });
    });

    test('fails with the refusal of MSBuild where a forwarded switch ends the run before its binary log', async ({ workspace }) => {
        const graph = await workspace.write({ 'lib/lib.csproj': project([]), ...declared({ lib: [] }) }).graph({});

        const outcome = Schema.Struct({ stdout: Schema.String.check(Schema.makeFilter((output) => output.includes('error MSB1001:') && output.includes('Switch: --unknown'))) });

        await expect(Array.fromAsync(build({ project: 'lib/lib.csproj', command: DEBUG, __unparsed__: ['--unknown'] }, workspace.context({ graph, project: 'lib', target: 'build' })))).rejects.toSatisfy(matchError(outcome));
    });

    test('stamps each project with its own span from the binary log of the run, the referenced project ending before its referrer', async ({ workspace }) => {
        const graph = await workspace.write({ 'lib/lib.csproj': project([]), 'lib/Shapes.cs': 'namespace Lib;\n\npublic static class Shapes;\n', 'app/app.csproj': project(['../lib/lib.csproj']), 'app/Views.cs': 'namespace App;\n\npublic static class Views;\n', ...declared({ lib: [], app: ['lib'] }) }).graph({});
        const before = vi.getRealSystemTime();

        const ran = Record.fromIterableWith(
            await Array.fromAsync(build(createTaskGraph(graph, {}, ['lib', 'app'], ['build'], undefined, {}), { 'lib:build': { project: 'lib/lib.csproj', command: DEBUG }, 'app:build': { project: 'app/app.csproj', command: DEBUG } }, {}, workspace.context({ graph, project: 'app', target: 'build' }))),
            ({ task, result }) => [task, result] as const,
        );

        const after = vi.getRealSystemTime();

        expect(Record.map(ran, ({ startTime = 0, endTime = 0 }) => [before, startTime, endTime, after].filter((at, index, times) => at < (times[index - 1] ?? at)))).toStrictEqual({ 'lib:build': [], 'app:build': [] });
        expect((ran['app:build']?.endTime ?? 0) - (ran['lib:build']?.endTime ?? 0)).toBeGreaterThan(0);
    });
});

describe('batch order', () => {
    test.for([
        { label: 'topological', order: ['c', 'b', 'a', 'd'] },
        { label: 'reverse', order: ['a', 'b', 'c', 'd'] },
    ])('runs a batch only after the batches holding the tasks it depends on, in as many runs as the order needs ($label input)', async ({ order }, { workspace, scratch }) => {
        const folder = scratch('dotnet-batches-');
        const graph = await workspace.write(declared({ a: ['b'], b: ['c'], c: [], d: [] })).graph({});
        workspace.commands(
            { dotnet: `[ "$1" = --version ] && exec /bin/echo 10.0.100\n[ "$1" = publish ] && /bin/mkdir -p "$4" && exec /usr/bin/touch "$4/MsbuildAnalyzer.dll"\n[ "$2" = results ] && exec /usr/bin/printf '{"projects":{},"batchErrors":""}'\necho $(/usr/bin/sed 's#.*/##' "\${2%/*}/projects") >> ${folder}/runs.log` },
            { folder, path: '' },
        );

        await Array.fromAsync(
            build(
                createTaskGraph(graph, {}, order, ['build'], undefined, {}),
                { 'a:build': { project: 'a/a.csproj', command: DEBUG }, 'b:build': { project: 'b/b.csproj', command: ['build', '--configuration', 'Release'] }, 'c:build': { project: 'c/c.csproj', command: DEBUG }, 'd:build': { project: 'd/d.csproj', command: DEBUG } },
                {},
                workspace.context({ graph, project: 'a', target: 'build' }),
            ),
        );

        expect(readFileSync(join(folder, 'runs.log'), 'utf-8')).toBe('c.csproj d.csproj\nb.csproj\na.csproj\n');
    });
});
