import plugin from '@rasm/nx-rhino';
import { installYak } from '@rasm/nx-rhino/executors/install/executor';
import { packYak } from '@rasm/nx-rhino/executors/pack/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Schema } from 'effect';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

// --- [MODELS] --------------------------------------------------------------------------

const PublishOptions = Schema.Struct({ commands: Schema.Array(Schema.Union([Schema.String, Schema.Array(Schema.String)])), credentials: Schema.Array(Schema.String) });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Yak and Rhino target inference', () => {
    it.for([
        { platforms: '<ItemGroup><SupportedPlatform Remove="@(SupportedPlatform)" /><SupportedPlatform Include="macOS" /></ItemGroup>', expected: 'mac' },
        { platforms: '', expected: 'any' },
    ])('derives Yak --platform ($expected) from MSBuild SupportedPlatform and leaves metadata.platforms to @rasm/nx-dotnet', async ({ platforms, expected }, { workspace }) => {
        const graph = await workspace
            .write({
                'apps/Arches/Arches.csproj': `<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n    <TargetExt>.rhp</TargetExt>\n    <IsPublishable>true</IsPublishable>\n    <Version>0.1.0</Version>\n  </PropertyGroup>\n${platforms}</Project>\n`,
                'libs/Plain/Plain.csproj': '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFramework>net10.0</TargetFramework></PropertyGroup></Project>\n',
            })
            .graph(plugin, { outputPath: 'out/package', source: 'out/publish' });
        const target = graph.nodes['Arches']?.data.targets;
        const packOptions = Schema.decodeUnknownSync(packYak.options)(target?.['pack']?.options);
        const installOptions = Schema.decodeUnknownSync(installYak.options)(target?.['install']?.options);
        const publishOptions = Schema.decodeUnknownSync(PublishOptions)(target?.['nx-release-publish']?.options);
        const declaredPlatforms: unknown = graph.nodes['Arches']?.data.metadata?.['platforms'];

        expect({
            plainIgnored: 'Plain' in graph.nodes,
            technologies: graph.nodes['Arches']?.data.metadata?.technologies,
            platforms: declaredPlatforms,
            tags: graph.nodes['Arches']?.data.tags,
            packPlatform: packOptions.platform,
            packTech: target?.['pack']?.metadata?.technologies,
            installName: installOptions.name,
            publish: publishOptions,
            publishTech: target?.['nx-release-publish']?.metadata?.technologies,
            hasAttach: 'attach' in (target ?? {}),
        }).toStrictEqual({
            plainIgnored: false,
            technologies: ['rhino', 'yak'],
            platforms: undefined,
            tags: ['release'],
            packPlatform: expected,
            packTech: ['yak'],
            installName: 'Arches',
            publish: { commands: ['YAK_TOKEN="$YAK_TOKEN" yak push {args.file}'], credentials: ['YAK_TOKEN'] },
            publishTech: ['yak'],
            hasAttach: true,
        });
    });

    it('inherits TargetExt and RhinoHost from ancestor Directory.Build.props and honors custom options', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'products/apps/rhino/Directory.Build.props': '<Project><PropertyGroup><RhinoHost>true</RhinoHost><TargetExt>.rhp</TargetExt><IsPublishable>true</IsPublishable></PropertyGroup></Project>\n',
                'products/apps/rhino/Arches/Arches.csproj': '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><Version>0.1.0</Version></PropertyGroup><ItemGroup><SupportedPlatform Remove="Windows" /></ItemGroup></Project>\n',
            })
            .graph(plugin, { packTargetName: 'bundle', installTargetName: 'deploy-local', outputPath: '.artifacts/yak/{projectName}/{version}', source: 'out/publish', yakCredential: 'RHINO_PACKAGE_TOKEN', yakSource: 'https://yak.example.test' });
        const targets = graph.nodes['Arches']?.data.targets ?? {};
        const pack = Schema.decodeUnknownSync(packYak.options)(targets['bundle']?.options);
        const publish = Schema.decodeUnknownSync(PublishOptions)(targets['nx-release-publish']?.options);

        expect({ pack, installDeps: targets['deploy-local']?.dependsOn, publish, versionOptions: graph.nodes['Arches']?.data.release?.version?.versionActionsOptions }).toStrictEqual({
            pack: { source: 'out/publish', outputPath: '.artifacts/yak/Arches/0.1.0', platform: 'mac', outputs: ['.artifacts/yak/Arches/0.1.0/*.yak'] },
            installDeps: ['bundle'],
            publish: { commands: ['YAK_TOKEN="$RHINO_PACKAGE_TOKEN" yak push {args.file} --source https://yak.example.test'], credentials: ['RHINO_PACKAGE_TOKEN'] },
            versionOptions: { manifests: ['Arches.csproj'], source: 'https://yak.example.test' },
        });

        await expect(workspace.graph(plugin, { yakCredential: 'BAD NAME' })).rejects.toSatisfy(matchError(Schema.TaggedStruct('SchemaError', { stack: Schema.String.check(Schema.isPattern(/yakCredential/v)) })));
    });
});
