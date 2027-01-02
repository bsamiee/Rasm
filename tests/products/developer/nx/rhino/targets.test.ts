import { spawnSync } from 'node:child_process';
import process from 'node:process';
import plugin from '@rasm/nx-rhino';
import { packExecutor } from '@rasm/nx-rhino/executors/pack/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Formatter, Record, Schema } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { computeAffectedTasks } from 'nx/src/project-graph/affected/affected-tasks';
import { calculateFileChanges } from 'nx/src/project-graph/file-utils';
import { describe, expect, vi } from 'vitest';
import { rhinoPlugIn } from '#/rhino-plug-in';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSystems = Schema.decodeUnknownSync(Schema.Struct({ platforms: Schema.Array(Schema.String) }));

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

// --- [TESTS] ---------------------------------------------------------------------------

describe('pack', () => {
    it.for([
        { case: 'a library published through an isolated Rhino shell', files: { 'Arches/Arches.csproj': rhinoPlugIn({ TargetExt: '.dll', PublishExtension: '.rhp' }) }, platform: 'any' },
        { case: 'a Grasshopper assembly dropping macOS', files: { 'Arches/Arches.csproj': rhinoPlugIn({ TargetExt: '.gha' }, '  <ItemGroup>\n    <SupportedPlatform Remove="macOS" />\n  </ItemGroup>\n') }, platform: 'win' },
        {
            case: 'a plug-in whose Directory.Build.props names its extension and whose project drops Windows from the SDK platforms',
            files: {
                'Directory.Build.props': '<Project>\n  <PropertyGroup>\n    <TargetExt>.rhp</TargetExt>\n    <IsPublishable>true</IsPublishable>\n  </PropertyGroup>\n</Project>\n',
                'Arches/Arches.csproj': '<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n  </PropertyGroup>\n  <ItemGroup>\n    <SupportedPlatform Remove="Windows" />\n  </ItemGroup>\n</Project>\n',
            },
            platform: 'mac',
        },
        { case: 'a plug-in stating no platform', files: { 'Arches/Arches.csproj': rhinoPlugIn() }, platform: 'any' },
    ])('packs for the Yak platform $platform from $case', async ({ files, platform }, { workspace }) => {
        vi.spyOn(process, 'platform', 'get').mockReturnValue('linux');

        const graph = await workspace.write(files).graph(plugin, { outputPath: 'out/package' });

        await expect(workspace.targetOptions(packExecutor.options, { graph, project: 'Arches', target: 'pack' })).resolves.toMatchObject({ platform });
    });

    it.for([
        { supported: 'macOS', system: 'darwin' },
        { supported: 'Windows', system: 'win32' },
    ])('registers pack, install, dev, and release publish for a plug-in supporting $supported alone, uncached and without inputs on every other system', async ({ supported, system }, { workspace }) => {
        const { nodes } = await workspace.write({ 'Arches/Arches.csproj': rhinoPlugIn({ Version: '0.1.0', Configurations: 'Debug;Release' }, `  <ItemGroup>\n    <SupportedPlatform Remove="@(SupportedPlatform)" />\n    <SupportedPlatform Include="${supported}" />\n  </ItemGroup>\n`) }).graph(plugin);
        const targets = nodes['Arches']?.data.targets ?? {};
        const isOtherPlatform = process.platform !== system;

        expect(['pack', 'install', 'dev', 'nx-release-publish'].map((name) => [decodeSystems(targets[name]?.metadata).platforms, targets[name]?.cache === false && targets[name].inputs?.length === 0])).toStrictEqual(Array.replicate([[system], isOtherPlatform], 4));
    });

    it('declares MSBuild configurations on pack, states the Rhino hosts of install and dev, and selects pack when a build source changes', async ({ workspace }) => {
        const graph = await workspace
            .write({ 'Arches/Arches.csproj': rhinoPlugIn({ Configurations: 'Debug;Release' }), 'Arches/Command.cs': 'class Command;\n', 'Arches/project.json': Formatter.formatJson({ name: 'Arches', targets: { build: { executor: 'nx:noop', inputs: ['default'], outputs: ['{workspaceRoot}/out/publish'] } } }) })
            .graph(plugin, { outputPath: 'out/package' });
        const targets = graph.nodes['Arches']?.data.targets ?? {};
        const rhinoHosts = ['darwin', 'win32'];
        const { affectedTaskIds } = await computeAffectedTasks({ projectGraph: graph, nxJson: readNxJson(workspace.root), targets: ['pack'], touchedFiles: calculateFileChanges(['Arches/Command.cs']) });

        expect({ configurations: Record.keys(targets['pack']?.configurations ?? {}).toSorted(), install: decodeSystems(targets['install']?.metadata).platforms, dev: decodeSystems(targets['dev']?.metadata).platforms, affected: affectedTaskIds.has('Arches:pack') }).toStrictEqual({
            configurations: ['release'],
            install: rhinoHosts,
            dev: rhinoHosts,
            affected: true,
        });
    });

    it.for([
        { case: 'a publishable class library', project: rhinoPlugIn({ TargetExt: '.dll' }) },
        { case: 'a plug-in that is not publishable', project: rhinoPlugIn({ IsPublishable: 'false' }) },
    ])('infers no project from $case', async ({ project }, { workspace }) => {
        const { nodes } = await workspace.write({ 'Arches/Arches.csproj': project }).graph(plugin);

        expect(nodes).not.toHaveProperty('Arches');
    });
});

describe('release', () => {
    it.for([
        { version: 'states its Version', properties: { Version: '0.1.0' }, released: ['nx-release-publish', 'attach'] },
        { version: 'states no Version', properties: {}, released: [] },
    ])('publishes and attaches the archives of a plug-in that $version', async ({ properties, released }, { workspace }) => {
        const { nodes } = await workspace.write({ 'Arches/Arches.csproj': rhinoPlugIn(properties) }).graph(plugin);

        const targets = Record.keys(nodes['Arches']?.data.targets ?? {});

        expect(['nx-release-publish', 'attach'].filter((target) => targets.includes(target))).toStrictEqual(released);
    });

    it.for([
        { credential: 'the default YAK_TOKEN', options: {}, variable: 'YAK_TOKEN', source: [] },
        { credential: 'a named variable, to a source holding a quote and a space', options: { yakCredential: 'RHINO_PACKAGE_TOKEN', yakSource: "https://yak.example.test/it's here" }, variable: 'RHINO_PACKAGE_TOKEN', source: ['--source', "https://yak.example.test/it's here"] },
    ])('pushes each archive with the token in $credential', async ({ options, variable, source }, { workspace }) => {
        const graph = await workspace
            .commands({ yak: `printf '%s\n' "$YAK_TOKEN" "$@"` })
            .write({ 'Arches/Arches.csproj': rhinoPlugIn({ Version: '0.1.0' }) })
            .graph(plugin, options);
        const { commands } = await Schema.decodeUnknownPromise(Schema.Struct({ commands: Schema.Tuple([Schema.String]) }))(graph.nodes['Arches']?.data.targets?.['nx-release-publish']?.options);

        const { stdout } = spawnSync('sh', ['-c', commands[0].replaceAll('{args.file}', 'arches-0.1.0-rh9_0-any.yak')], { encoding: 'utf-8', env: { ...process.env, [variable]: 'token value' } });

        expect(stdout.split('\n').slice(0, -1)).toStrictEqual(['token value', 'push', 'arches-0.1.0-rh9_0-any.yak', ...source]);
    });

    it.for([{ yakCredential: 'BAD NAME' }, { yakCredential: '1TOKEN' }, { yakCredential: 'TOKEN;rm' }])('refuses a yakCredential of $yakCredential, which names no variable', async (options, { workspace }) => {
        workspace.write({ 'Arches/Arches.csproj': rhinoPlugIn({ Version: '0.1.0' }) });

        await expect(workspace.graph(plugin, options)).rejects.toSatisfy(matchError(Schema.TaggedStruct('SchemaError', { stack: Schema.String.check(Schema.isPattern(/yakCredential/v)) })));
    });
});
