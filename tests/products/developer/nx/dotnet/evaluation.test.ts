import { execFileSync } from 'node:child_process';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Formatter, Record, Schema, Struct } from 'effect';
import { describe, expect } from 'vitest';
import { test } from '#/msbuild-analyzer';

// --- [TYPES] ---------------------------------------------------------------------------

const Report = Schema.fromJsonString(Schema.Struct({ nodes: Schema.Array(Schema.StructWithRest(Schema.Struct({ file: Schema.String }), [Schema.Record(Schema.String, Schema.Unknown)])), variables: Schema.Array(Schema.String) }));

// --- [FIXTURES] ------------------------------------------------------------------------

const project = (...elements: readonly string[]) => `<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFramework>net10.0</TargetFramework></PropertyGroup>${elements.join('')}</Project>`;
const properties = (stated: Record.ReadonlyRecord<string, string>) => `<PropertyGroup>${Record.collect(stated, (name, value) => `<${name}>${value}</${name}>`).join('')}</PropertyGroup>`;
const reference = (id: string) => `<ItemGroup><PackageReference Include="${id}" Version="1.0.0" /></ItemGroup>`;
const documented = (directory: string, options = '') => project(properties({ OpenApiDocumentsDirectory: directory, OpenApiGenerateDocumentsOptions: options }));
const documents = (...listed: readonly string[]) => ({ evaluated: { documents: listed }, declared: [{ configuration: 'Release', documents: listed }] });
const configs = (...folders: readonly string[]) => ['', ...folders.map((folder) => `${folder}/`)].flatMap((folder) => [`${folder}.editorconfig`, `${folder}.globalconfig`]);
const locked = (direct: string, id: string, version: string, dependencies: Record.ReadonlyRecord<string, string> = {}) => ({ [id]: { type: direct, resolved: version, contentHash: `sha512-${id.toLowerCase()}`, dependencies, ...(direct === 'Direct' && { requested: `[${version}, )` }) } });

const SUPPORT = {
    'shared/Directory.Build.props': '<Project><Import Project="$(MSBuildThisFileDirectory)build/Common.props" /></Project>',
    'shared/build/Common.props': '<Project><Target Name="Generate" BeforeTargets="CoreCompile" Inputs="$(MSBuildThisFileDirectory)../schema/api%3Bv2.json;$(MSBuildThisFileDirectory)../schema/options.json" Outputs="$(IntermediateOutputPath)api.g.cs" /></Project>',
    'shared/src/Shared.cs': 'class Shared;',
    'shared/apps/Lib/build/Local.props': '<Project />',
    ...Struct.Record(['shared/config/stylecop.json', 'shared/schema/api;v2.json', 'shared/schema/options.json', 'shared/licenses/tool.lic', 'nearest/global.json', 'nearest/apps/global.json'], '{}'),
    ...Struct.Record(['nearest/Directory.Build.props', 'nearest/apps/Lib/Directory.Build.props'], '<Project />'),
    ...Struct.Record(['cascading/NuGet.Config', 'cascading/apps/Lib/nuget.config'], '<configuration />'),
    'cascading/apps/Lib/Lib.cs': 'class Lib;',
    'redirected/Directory.Build.props': String.raw`<Project><PropertyGroup><BaseOutputPath>..\..\out\$(MSBuildProjectName)\bin\</BaseOutputPath></PropertyGroup></Project>`,
    'redirected/out/Lib/bin/Generated.cs': 'class Generated;',
    'central/Directory.Build.props': `<Project>${properties({ ManagePackageVersionsCentrally: 'true' })}</Project>`,
    'central/Directory.Packages.props': '<Project><ItemGroup><PackageVersion Include="Unused.Package" Version="1.0.0" /></ItemGroup></Project>',
    'relocated/Directory.Build.props': `<Project>${properties(Record.mapEntries({ BaseOutputPath: 'bin', BaseIntermediateOutputPath: 'obj' }, (folder, name) => [name, `$(MSBuildThisFileDirectory)dist/$(MSBuildProjectName)/${folder}/`]))}</Project>`,
    'layout/Directory.Build.props': `<Project>${properties({ UseArtifactsOutput: 'true' })}</Project>`,
    'release/Directory.Build.props': `<Project>${properties({ Version: '2.0.0' })}</Project>`,
    'locked/App/packages.lock.json': Formatter.formatJson({
        version: 2,
        dependencies: {
            'net10.0': { ...locked('Direct', 'Serilog.Sinks.File', '7.0.0', { Serilog: '4.3.0', 'Serilog.Formatting': '1.0.0' }), ...locked('Transitive', 'Serilog', '4.3.0'), ...locked('Transitive', 'Serilog.Formatting', '1.0.0', { Serilog: '4.3.0' }), core: { type: 'Project' } },
            'net10.0-windows': { ...locked('Direct', 'serilog', '4.3.0', { 'Serilog.Platform': '2.0.0' }), ...locked('Transitive', 'Serilog.Platform', '2.0.0') },
        },
    }),
    'locked/Custom/locks/custom.json': Formatter.formatJson({ version: 2, dependencies: { 'net10.0': {} } }),
    ...Struct.Record(['stated/Rules/AnalyzerReleases.Shipped.md', 'stated/Rules/AnalyzerReleases.Unshipped.md'], ''),
    'cases/RhinoBench/Directory.Build.props': `<Project><PropertyGroup><Configurations>Interface;Headless;Debug</Configurations><Configuration Condition="'$(Configuration)' == ''">Headless</Configuration><Optimize Condition="'$(Configuration)' != 'Debug'">true</Optimize><NxBenchArguments Condition="'$(Configuration)' == 'Interface'">--anyCategories Interface</NxBenchArguments><NxBenchSuite Condition="'$(Configuration)' == 'Interface'">Interface</NxBenchSuite></PropertyGroup></Project>`,
    'requested/Core/Core.csproj': project(),
    'requested/Unrelated/Unrelated.csproj': project(),
};

const CASES: Record.ReadonlyRecord<string, readonly [text: string, node: Record.ReadonlyRecord<string, unknown>]> = {
    'docs/Inside/Inside.csproj': [documented('openapi'), documents('docs/Inside/openapi/Inside.json', 'docs/Inside/openapi/Inside_*.json')],
    'docs/Above/Above.csproj': [documented('$(MSBuildProjectDirectory)/../../contracts/Above'), documents('contracts/Above/Above.json', 'contracts/Above/Above_*.json')],
    'docs/Equals/Equals.csproj': [documented('openapi', '--file-name=PublicApi'), documents('docs/Equals/openapi/PublicApi.json', 'docs/Equals/openapi/PublicApi_*.json')],
    'docs/Quoted/Quoted.csproj': [documented('openapi', '--file-name &quot;Public-Api_v2&quot;'), documents('docs/Quoted/openapi/Public-Api_v2.json', 'docs/Quoted/openapi/Public-Api_v2_*.json')],
    'docs/Off/Off.csproj': [project(properties({ OpenApiGenerateDocumentsOnBuild: 'false', OpenApiDocumentsDirectory: 'openapi' })), documents()],
    'docs/Outside/Outside.csproj': [documented('$(MSBuildProjectDirectory)/../../../../outside-workspace/openapi'), documents()],
    'docs/Restore/Restore.csproj': [documented('obj/'), documents()],
    'docs/Output/Output.csproj': [documented('bin/$(Configuration)/$(TargetFramework)/openapi'), documents()],
    'docs/Selected/Selected.csproj': [
        project(
            properties({ OpenApiDocumentsDirectory: 'contracts/$(Configuration)', OpenApiGenerateDocumentsOnBuild: 'false' }),
            `<PropertyGroup Condition="'$(Configuration)' == 'Release'"><OpenApiGenerateDocumentsOnBuild>true</OpenApiGenerateDocumentsOnBuild><OpenApiGenerateDocumentsOptions>--file-name Partner</OpenApiGenerateDocumentsOptions></PropertyGroup>`,
        ),
        { evaluated: { documents: [] }, declared: [{ configuration: 'Release', documents: ['docs/Selected/contracts/Release/Partner.json', 'docs/Selected/contracts/Release/Partner_*.json'] }] },
    ],
    'docs/Plain/Plain.csproj': [project(), documents()],
    'shared/apps/Lib/Lib.csproj': [
        project('<Import Project="build/Local.props" />', '<ItemGroup><Compile Include="../../src/Shared.cs" Link="Shared.cs" /><AdditionalFiles Include="../../config/**/*.json" /><UpToDateCheckInput Include="../../licenses/tool.lic" /></ItemGroup>'),
        {
            inputs: ['shared/Directory.Build.props', 'shared/build/Common.props', 'shared/config/**/*.json', 'shared/licenses/tool.lic', 'shared/schema/api;v2.json', 'shared/schema/options.json', 'shared/src/Shared.cs', ...configs('shared', 'shared/src')].toSorted(),
            testInputs: ['shared/Directory.Build.props', 'shared/build/Common.props'],
        },
    ],
    'nearest/apps/Lib/Lib.csproj': [project(), { inputs: ['nearest/apps/global.json'] }],
    'cascading/apps/Lib/Lib.csproj': [project(), { inputs: ['cascading/NuGet.Config', ...configs('cascading', 'cascading/apps')].toSorted(), testInputs: ['cascading/NuGet.Config'], imports: ['cascading/NuGet.Config', 'cascading/apps/Lib/nuget.config'] }],
    'redirected/apps/Lib/Lib.csproj': [project('<ItemGroup><Compile Include="$(BaseOutputPath)Generated.cs" /></ItemGroup>'), { inputs: ['redirected/Directory.Build.props', ...configs('redirected', 'redirected/out', 'redirected/out/Lib')].toSorted() }],
    'central/apps/Lib/Lib.csproj': [project(), Struct.Record(['inputs', 'testInputs'], ['central/Directory.Build.props'])],
    'apps/Lib/Lib.csproj': [project(), { restored: ['apps/Lib/obj/Lib.csproj.nuget.g.props', 'apps/Lib/obj/Lib.csproj.nuget.g.targets'] }],
    'apps/Multi/Multi.csproj': [
        '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFrameworks>net10.0;net9.0</TargetFrameworks></PropertyGroup></Project>',
        { evaluated: { outputs: ['apps/Multi/bin/Debug/net10.0', 'apps/Multi/bin/Debug/net9.0', 'apps/Multi/obj/Debug/net10.0/ref/Multi.dll', 'apps/Multi/obj/Debug/net9.0/ref/Multi.dll'] } },
    ],
    'apps/Private/Private.csproj': [project(properties({ IsPublishable: 'false' })), { declared: [{ configuration: 'Release', published: [] }] }],
    'relocated/src/Core/Core.csproj': [project(), { evaluated: { outputs: ['relocated/dist/Core/bin/Debug/net10.0', 'relocated/dist/Core/obj/Debug/net10.0/ref/Core.dll'], packed: 'relocated/dist/Core/bin/Debug' } }],
    'tests/Platform/Platform.csproj': [project(properties({ OutputType: 'Exe', IsTestingPlatformApplication: 'true' })), { test: true, testResults: 'tests/Platform/TestResults/Platform.csproj' }],
    'layout/tests/ApiTests/ApiTests.csproj': [project(properties({ IsTestProject: 'true' })), { test: true, testResults: 'layout/artifacts/test/layout/tests/ApiTests/ApiTests.csproj' }],
    'locked/App/App.csproj': [
        project(),
        {
            locks: ['locked/App/packages.lock.json'],
            packages: [
                { id: 'Serilog.Sinks.File', version: '7.0.0', hash: 'sha512-serilog.sinks.file', direct: true, dependencies: ['Serilog', 'Serilog.Formatting'] },
                { id: 'Serilog', version: '4.3.0', hash: 'sha512-serilog', direct: true, dependencies: ['Serilog.Platform'] },
                { id: 'Serilog.Formatting', version: '1.0.0', hash: 'sha512-serilog.formatting', direct: false, dependencies: ['Serilog'] },
                { id: 'Serilog.Platform', version: '2.0.0', hash: 'sha512-serilog.platform', direct: false, dependencies: [] },
            ],
        },
    ],
    'locked/Custom/Custom.csproj': [project(properties({ NuGetLockFilePath: 'locks/custom.json' })), { locks: ['locked/Custom/locks/custom.json'] }],
    'stated/Plugin/Plugin.csproj': [
        `<Project Sdk="Microsoft.NET.Sdk">${properties({ TargetFrameworks: 'net10.0;net10.0-windows', EnableWindowsTargeting: 'true', TestHost: 'rhino' })}<ItemGroup><NxImplicitDependency Include="Host" /><NxTestPackage Include="Shell" /></ItemGroup><ItemGroup Condition="'$(TargetFramework)' == 'net10.0-windows'"><NxEnvironmentInput Include="HOST_INSTALLER" /><NxTestPackage Include="Installer" /></ItemGroup></Project>`,
        { testHost: 'rhino', projectType: 'library', environment: expect.arrayContaining(['HOST_INSTALLER']), testPackages: ['Installer', 'Shell'], implicit: [{ name: 'Host', linked: true, copied: true }], platforms: ['Linux', 'Windows', 'macOS'] },
    ],
    'stated/App/App.csproj': [project(), { releases: null }],
    'stated/Rules/Rules.csproj': [project(), { releases: { shipped: 'stated/Rules/AnalyzerReleases.Shipped.md', unshipped: 'stated/Rules/AnalyzerReleases.Unshipped.md' } }],
    'release/Own/Own.csproj': [project(properties({ Version: '1.0.0', PackageId: 'acme-own' })), { name: 'acme-own', version: '1.0.0' }],
    'release/Inherited/Inherited.csproj': [project(properties({ IsPackable: 'false', PackageId: 'acme-inherited' })), { name: 'Inherited', version: null }],
    'cases/TestSdk/TestSdk.csproj': [project(reference('microsoft.net.test.sdk')), { test: true }],
    'cases/TestingPackage/TestingPackage.csproj': [project(reference('Microsoft.Testing.Platform')), { test: true }],
    'cases/TestingPrefix/TestingPrefix.csproj': [project(reference('Microsoft.Testing.Extensions.TrxReport')), { test: false }],
    'cases/Declined/Declined.csproj': [project(properties({ IsTestProject: 'false' }), reference('Microsoft.NET.Test.Sdk')), { test: false }],
    'cases/NoPlatform/NoPlatform.csproj': [project(properties({ IsTestingPlatformApplication: 'false' }), reference('Microsoft.NET.Test.Sdk')), { test: true }],
    'cases/OneFramework/OneFramework.csproj': [`<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFrameworks>net10.0;net9.0</TargetFrameworks></PropertyGroup><PropertyGroup Condition="'$(TargetFramework)' == 'net9.0'"><IsTestProject>true</IsTestProject></PropertyGroup></Project>`, { test: true }],
    'cases/ReleaseTest/ReleaseTest.csproj': [project(`<PropertyGroup Condition="'$(Configuration)' == 'Release'"><IsTestProject>true</IsTestProject></PropertyGroup>`), { test: true }],
    'cases/RhinoBench/RhinoBench.csproj': [
        project(properties({ OutputType: 'Exe', BenchHost: 'rhino' }), reference('BenchmarkDotNet')),
        {
            benchHost: 'rhino',
            evaluated: { configuration: 'Headless' },
            benchmarks: [
                { configuration: 'Headless', arguments: [], suite: '' },
                { configuration: 'Interface', arguments: ['--anyCategories', 'Interface'], suite: 'Interface' },
            ],
        },
    ],
    'requested/App/App.csproj': [project(properties({ Stamp: '$(ProofSchemaRoot)$(ProofSchemaEdition)' }), '<ItemGroup><ProjectReference Include="../Core/Core.csproj" /></ItemGroup>'), { environment: expect.arrayContaining(['ProofSchemaRoot']) }],
};

const it = test.extend('evaluated', { scope: 'file' }, ({ fileWorkspace }) => {
    const { root } = fileWorkspace.write({ ...SUPPORT, ...Record.map(CASES, ([text]) => text) });
    const analyzer = join(fileURLToPath(import.meta.resolve('@rasm/nx-dotnet/package.json')), '../msbuild/dist/MsbuildAnalyzer.dll');
    execFileSync(...fileWorkspace.spawned('dotnet', ['restore', 'apps/Lib/Lib.csproj'], { stdio: 'ignore' }));
    const [command, words, options] = fileWorkspace.spawned('dotnet', [analyzer, root], { encoding: 'utf-8', input: Record.keys(CASES).join('\n') });
    return Schema.decodeSync(Report)(execFileSync(command, words, { ...options, env: { ...options.env, ProofSchemaRoot: 'schemas', ProofUnrelated: 'other' } }));
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('MsbuildAnalyzer', () => {
    it.for(Record.toEntries(CASES))('evaluates %s', ([file, [, node]], { evaluated }) => {
        expect(evaluated.nodes.find((held) => held.file === file)).toMatchObject(node);
    });

    it('evaluates the requested projects and those they reference, naming the variables evaluation read', ({ evaluated: { nodes, variables } }) => {
        expect(
            nodes
                .map(Struct.get('file'))
                .filter((file) => file.startsWith('requested/'))
                .toSorted(),
        ).toStrictEqual(['requested/App/App.csproj', 'requested/Core/Core.csproj']);
        expect(variables).toStrictEqual(expect.arrayContaining(['ProofSchemaRoot', 'ProofSchemaEdition']));
        expect(variables).not.toContain('ProofUnrelated');
    });
});
