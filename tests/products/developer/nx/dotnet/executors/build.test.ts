import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { readFile } from 'node:fs/promises';
import { basename, join } from 'node:path';
import { execPath } from 'node:process';
import { workspaceRoot } from '@nx/devkit';
import plugin from '@rasm/nx-dotnet';
import { buildExecutor } from '@rasm/nx-dotnet/executors/build/executor';
import { Formatter, Record, String, Struct } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/msbuild-analyzer';

// --- [FIXTURES] ------------------------------------------------------------------------

const BUILD_CHECK = {
    '.editorconfig': [
        'root = true',
        '[*]',
        ...readFileSync(join(workspaceRoot, '.editorconfig'), 'utf-8')
            .split('\n')
            .filter((row) => /^build_check\.\w+\.severity\s*=\s*none\b/v.test(row)),
    ].join('\n'),
};

const project = (properties: string, references: readonly string[] = []) =>
    `<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n${properties}  </PropertyGroup>\n  <ItemGroup>\n${references.map((reference) => `    <ProjectReference Include="${reference.replaceAll('&', '&amp;').replaceAll("'", '&apos;')}" />\n`).join('')}  </ItemGroup>\n</Project>\n`;

const declared = (dependencies: Record.ReadonlyRecord<string, readonly string[]>, configurations: Record.ReadonlyRecord<string, string> = {}) => ({
    ...BUILD_CHECK,
    ...Record.mapEntries(dependencies, (implicitDependencies, name) => [
        `${name}/project.json`,
        Formatter.formatJson({ name, implicitDependencies, targets: { build: { executor: '@rasm/nx-dotnet:build', dependsOn: ['^build'], options: { project: `${name}/${name}.csproj`, command: ['msbuild', '-restore', '-t:Build', `-p:Configuration=${configurations[name] ?? 'Debug'}`] } } } }),
    ]),
});

// --- [TESTS] ---------------------------------------------------------------------------

describe.concurrent('configurations and outputs', () => {
    test('builds a reference with XML punctuation in its own default configuration and caches the assemblies its consumers read without files an earlier build left', async ({ workspace }) => {
        const folder = "libs/Core & Kit's";
        const graph = await workspace
            .write({
                [`${folder}/Core.csproj`]: project(''),
                [`${folder}/Shapes.cs`]: 'namespace Core;\n\npublic static class Shapes;\n',
                'apps/App/App.csproj': project('    <Configurations>Debug;Release;Interface</Configurations>\n', [`../../${folder}/Core.csproj`]),
                'apps/App/Views.cs': 'namespace App;\n\npublic static class Views;\n',
                'apps/App/bin/Interface/net10.0/Left.dll': '',
            })
            .graph(plugin);
        await workspace.run('dotnet', ['restore', 'apps/App/App.csproj']);
        const before = workspace.files();

        const core = await workspace.execute(buildExecutor, { graph, project: 'Core', target: 'build' });
        const { success } = await workspace.execute(buildExecutor, { graph, project: 'App', target: 'build', configuration: 'interface' });

        expect(core.success).toBe(true);

        const outputs = workspace.cached({ graph, project: 'App', target: 'build', configuration: 'interface' }).union(workspace.cached({ graph, project: 'Core', target: 'build' }));
        const newFiles = workspace.files().difference(before);
        const folders = (files: ReadonlySet<string>) => new Set(files.values().map((file) => file.split('/').slice(0, 4).join('/')));

        expect({ success, left: outputs.has('apps/App/bin/Interface/net10.0/Left.dll'), inside: folders(newFiles.intersection(outputs)), outside: folders(newFiles.difference(outputs)) }).toStrictEqual({
            success: true,
            left: false,
            inside: new Set(['apps/App/bin/Interface', `${folder}/bin/Debug`, 'apps/App/obj/Interface', `${folder}/obj/Debug`]),
            outside: new Set(['.cache/nx/workspace-data/msbuild', 'apps/App/obj/Interface', `${folder}/obj/Debug`]),
        });
    });

    test('builds a reference in the configuration it shares with a project whose default configuration it lacks', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'libs/Core/Core.csproj': project('    <Configurations>Debug;Release;Staging</Configurations>\n'),
                'libs/Core/Shapes.cs': 'namespace Core;\n\npublic static class Shapes;\n',
                'apps/App/App.csproj': project('    <Configurations>Interface;Staging</Configurations>\n    <Configuration>Interface</Configuration>\n', ['../../libs/Core/Core.csproj']),
                'apps/App/Views.cs': 'namespace App;\n\npublic static class Views;\n',
            })
            .graph(plugin);
        await workspace.run('dotnet', ['restore', 'apps/App/App.csproj']);
        const before = workspace.files();

        await expect(workspace.execute(buildExecutor, { graph, project: 'Core', target: 'build', configuration: 'staging' })).resolves.toMatchObject({ success: true });

        const { success } = await workspace.execute(buildExecutor, { graph, project: 'App', target: 'build', configuration: 'staging' });

        const buildFolders = workspace
            .files()
            .difference(before)
            .values()
            .filter((file) => file.includes('/bin/'))
            .map((file) => file.split('/').slice(0, 4).join('/'));

        expect({ success, buildFolders: new Set(buildFolders) }).toStrictEqual({ success: true, buildFolders: new Set(['apps/App/bin/Staging', 'libs/Core/bin/Staging']) });
    });

    test.for([
        { verb: 'publish', properties: '    <OutputType>Exe</OutputType>\n    <IsPublishable>true</IsPublishable>\n    <PublishDir>$(MSBuildProjectDirectory)/dist/</PublishDir>\n', source: 'return 0;\n', target: 'build', outputPattern: /^apps\/Tool\/dist\/Tool\.dll$/v },
        { verb: 'pack', properties: '    <IsPackable>true</IsPackable>\n    <Version>1.2.0</Version>\n', source: 'namespace Tool;\n\npublic static class Marker;\n', target: 'pack', outputPattern: /^apps\/Tool\/bin\/Debug\/Tool\.1\.2\.0\.nupkg$/v },
    ])('writes what MSBuild $verb produces within the outputs $target declares', async ({ properties, source, target, outputPattern }, { workspace }) => {
        const graph = await workspace.write({ 'apps/Tool/Tool.csproj': project(properties), 'apps/Tool/Tool.cs': source }).graph(plugin);
        await workspace.run('dotnet', ['msbuild', 'apps/Tool/Tool.csproj', '-restore', '-p:Configuration=Debug']);
        const before = workspace.files();

        const { success } = await workspace.execute(buildExecutor, { graph, project: 'Tool', target });

        const produced = [...workspace.files().difference(before)].filter((file) => outputPattern.test(file));

        expect({ success, produced: produced.length, cached: produced.filter((file) => workspace.cached({ graph, project: 'Tool', target }).has(file)).length }).toStrictEqual({ success: true, produced: 1, cached: 1 });
    });
});

describe.concurrent('one MSBuild run per batch', () => {
    test('fails only the project compiling a warning in another project root', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'lib/lib.csproj': project(''),
                'bad/bad.csproj': project('    <TreatWarningsAsErrors>true</TreatWarningsAsErrors>\n').replace('</ItemGroup>', '<Compile Include="../shared/Linked.cs" Link="Linked.cs" /></ItemGroup>'),
                'shared/Linked.cs': '#warning diagnostic from linked compilation\n',
                ...declared({ lib: [], bad: [] }),
            })
            .graph({});

        const terminalOutput: unknown = expect.stringMatching(/Linked\.cs\(1,\d+\): (?:error|warning) CS1030: .*diagnostic from linked compilation/v);

        await expect(workspace.batch(buildExecutor, { graph, projects: ['lib', 'bad'], target: 'build' })).resolves.toMatchObject({ 'lib:build': { success: true, terminalOutput: '' }, 'bad:build': { success: false, terminalOutput } });
    });

    test('reports each project as it ends, failing one with its own compiler errors only', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'lib/lib.csproj': project(''),
                'lib/Shapes.cs': 'namespace Lib;\n\npublic static class Shapes;\n',
                'app/app.csproj': project('', ['../lib/lib.csproj']),
                'app/Views.cs': 'namespace App;\n\npublic static class Views;\n',
                'bad/bad.csproj': project(''),
                'bad/Broken.cs': 'namespace Bad;\n\npublic static class Broken { public static int Value => Missing; }\n',
                ...declared({ lib: [], app: ['lib'], bad: [] }),
            })
            .graph({});

        const results = await workspace.batch(buildExecutor, { graph, projects: ['lib', 'app', 'bad'], target: 'build' });
        const missingName: unknown = expect.stringMatching(/^Broken\.cs\(3,57\): error CS0103: /v);

        expect(
            Record.map(results, ({ success, terminalOutput }) => ({
                success,
                lines: Iterator.from(String.linesIterator(terminalOutput))
                    .map((line) => basename(line))
                    .toArray(),
            })),
        ).toMatchObject({ 'lib:build': { success: true, lines: [] }, 'app:build': { success: true }, 'bad:build': { success: false, lines: [missingName] } });
    });

    test('fails every project of a run whose restore fails, as no project of it reaches the target the run names', { concurrent: false }, async ({ workspace }) => {
        const graph = await workspace
            .write({
                'lib/lib.csproj': project(''),
                'lib/Shapes.cs': 'namespace Lib;\n\npublic static class Shapes;\n',
                'app/app.csproj': project('    <RestorePackagesWithLockFile>true</RestorePackagesWithLockFile>\n    <RestoreLockedMode>true</RestoreLockedMode>\n', ['../core/core.csproj']),
                'core/core.csproj': project(''),
                'app/packages.lock.json': Formatter.formatJson({ version: 2, dependencies: { 'net10.0': {} } }),
                'app/Views.cs': 'namespace App;\n\npublic static class Views;\n',
                ...declared({ lib: [], app: [], core: [] }),
            })
            .graph({});

        const printed = vi.spyOn(console, 'error').mockReturnValue();

        const results = await workspace.batch(buildExecutor, { graph, projects: ['lib', 'app'], target: 'build' });

        expect(Record.map(results, Struct.pick(['success', 'terminalOutput']))).toStrictEqual({ 'lib:build': { success: false, terminalOutput: '' }, 'app:build': { success: false, terminalOutput: '' } });
        expect(printed.mock.calls.join('\n').match(/error NU1004/gv)).toHaveLength(1);
    });

    test('fails with the refusal of MSBuild where a forwarded switch ends the run', async ({ workspace }) => {
        const graph = await workspace.write({ 'lib/lib.csproj': project(''), ...declared({ lib: [] }) }).graph({});

        const terminalOutput: unknown = expect.stringMatching(/error MSB1001:[\s\S]*Switch: --unknown/v);

        await expect(workspace.execute(buildExecutor, { graph, project: 'lib', target: 'build' }, { __unparsed__: ['--unknown'] })).resolves.toMatchObject({ success: false, result: { terminalOutput } });
    });

    test('stamps each project of a run with its own span', async ({ workspace }) => {
        const graph = await workspace.write({ 'lib/lib.csproj': project(''), 'lib/Shapes.cs': 'namespace Lib;\n\npublic static class Shapes;\n', 'app/app.csproj': project(''), 'app/Views.cs': 'namespace App;\n\npublic static class Views;\n', ...declared({ lib: [], app: [] }) }).graph({});
        const before = vi.getRealSystemTime();

        const results = await workspace.batch(buildExecutor, { graph, projects: ['lib', 'app'], target: 'build' });

        const after = vi.getRealSystemTime();

        expect(Record.map(results, ({ startTime = 0, endTime = 0 }) => [before, startTime, endTime, after].filter((time, index, times) => time < (times[index - 1] ?? time)))).toStrictEqual({ 'lib:build': [], 'app:build': [] });
    });
});

describe('compiler server', () => {
    test('starts the compiler server of the selected SDK under the pipe its build names, where shared compilation is on', async ({ workspace, analyzer }) => {
        vi.stubEnv('SharedCompilationId', undefined);
        const calls = join(analyzer.folder, 'calls.log');
        const started = join(analyzer.folder, 'started');
        const server = join(analyzer.folder, 'sdk/10.0.100/Roslyn/bincore/VBCSCompiler.dll');
        analyzer.command(`case "$1" in --list-sdks) printf '%s\\n' '9.0.100 [${analyzer.folder}/sdk]' '10.0.100 [${analyzer.folder}/sdk]'; exit ;; '${server}') echo "$*" > '${started}'; exit ;; esac\necho "$*" >> '${calls}'`);
        execFileSync('mkfifo', [started]);
        const graph = await workspace.write({ '.stub/dotnet/sdk/10.0.100/Roslyn/bincore/VBCSCompiler.dll': '', ...declared({ lib: [] }) }).graph({});

        const [{ success }, launch] = await Promise.all([workspace.execute(buildExecutor, { graph, project: 'lib', target: 'build' }), readFile(started, 'utf-8')]);
        const pipeName = / -pipename:(?<pipe>\S+)\n$/v.exec(launch)?.groups?.['pipe'];

        expect([success, pipeName === undefined, readFileSync(calls, 'utf-8').includes(` -p:SharedCompilationId=${pipeName} `)]).toStrictEqual([true, false, true]);
    });
});

describe('batch order', () => {
    const it = test.extend('runs', ({ analyzer }) => {
        const log = join(analyzer.folder, 'runs.log');
        analyzer.command(`case "$1" in --list-sdks) exit ;; esac\nexec "${execPath}" --input-type=module -e '
import { appendFileSync, readFileSync } from "node:fs";
import { basename } from "node:path";
const [, log, , subject] = process.argv;
const listed = basename(subject) === "batch.slnx" ? readFileSync(subject, "utf-8").split("<Project ").slice(1).filter((row) => !row.includes("<Build ")).map((row) => row.split("\\"")[1]) : [];
appendFileSync(log, (listed.length > 0 ? listed : [subject]).map((file) => basename(file)).join(" ") + "\\n");
listed.forEach((project) => console.error(JSON.stringify({ project, success: true, terminalOutput: "", startTime: 0, endTime: 0 })));' "${log}" "$@"`);
        return () => [...String.linesIterator(readFileSync(log, 'utf-8'))];
    });

    it.for([
        { label: 'topological', order: ['c', 'b', 'a', 'd'] as const },
        { label: 'reverse', order: ['a', 'b', 'c', 'd'] as const },
    ])('runs together the projects of one command whose dependencies are built or in that run ($label input)', async ({ order }, { workspace, runs }) => {
        const graph = await workspace.write(declared({ a: ['b'], b: ['c'], c: [], d: ['c'] }, { b: 'Release' })).graph({});

        const results = await workspace.batch(buildExecutor, { graph, projects: order, target: 'build' });

        expect(Record.map(results, ({ success }) => success)).toStrictEqual({ 'a:build': true, 'b:build': true, 'c:build': true, 'd:build': true });
        expect(runs()).toStrictEqual(['c.csproj d.csproj', 'b.csproj', 'a.csproj']);
    });

    it('builds in one run the projects of one command, whichever configuration each states for the projects it reaches', async ({ workspace, runs }) => {
        const mode = (configuration: string) => ({ configuration, platform: 'AnyCPU' });
        const solutions = { first: { 'first/first.csproj': mode('Interface'), 'shared/shared.csproj': mode('Release') }, second: { 'second/second.csproj': mode('Interface') }, plain: {} };
        const graph = await workspace
            .write({
                ...BUILD_CHECK,
                ...Record.mapEntries(solutions, (solution, name) => [`${name}/project.json`, Formatter.formatJson({ name, targets: { build: { executor: '@rasm/nx-dotnet:build', options: { project: `${name}/${name}.csproj`, command: ['msbuild', '-t:Build', '-p:Configuration=Interface'], solution } } } })]),
            })
            .graph({});

        const results = await workspace.batch(buildExecutor, { graph, projects: ['first', 'second', 'plain'], target: 'build' });

        expect(Record.map(results, ({ success }) => success)).toStrictEqual({ 'first:build': true, 'second:build': true, 'plain:build': true });
        expect(runs()).toStrictEqual(['first.csproj second.csproj plain.csproj']);
    });
});
