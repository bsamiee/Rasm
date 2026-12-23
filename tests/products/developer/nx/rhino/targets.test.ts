import { spawnSync } from 'node:child_process';
import process from 'node:process';
import plugin from '@rasm/nx-rhino';
import { packYak } from '@rasm/nx-rhino/executors/pack/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record, Schema } from 'effect';
import { describe, expect } from 'vitest';
import { rhinoPlugIn } from '#/rhino-plug-in';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

// --- [TESTS] ---------------------------------------------------------------------------

describe('pack', () => {
    it.for([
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
        const graph = await workspace.write(files).graph(plugin, { outputPath: 'out/package' });

        await expect(workspace.targetOptions(packYak.options, { graph, project: 'Arches', target: 'pack' })).resolves.toMatchObject({ platform });
    });

    it.for([
        { supported: 'macOS', system: 'darwin' },
        { supported: 'Windows', system: 'win32' },
    ])('packs a plug-in supporting $supported alone on that system', async ({ supported, system }, { workspace }) => {
        const { nodes } = await workspace.write({ 'Arches/Arches.csproj': rhinoPlugIn({}, `  <ItemGroup>\n    <SupportedPlatform Remove="@(SupportedPlatform)" />\n    <SupportedPlatform Include="${supported}" />\n  </ItemGroup>\n`) }).graph(plugin);

        expect(Record.has(nodes['Arches']?.data.targets ?? {}, 'pack')).toBe(process.platform === system);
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
        { stated: 'states its Version', properties: { Version: '0.1.0' }, released: ['nx-release-publish', 'attach'] },
        { stated: 'states no Version', properties: {}, released: [] },
    ])('publishes and attaches the archives of a plug-in that $stated', async ({ properties, released }, { workspace }) => {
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
