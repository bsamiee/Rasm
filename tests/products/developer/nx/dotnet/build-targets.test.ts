import { execFileSync, spawnSync } from 'node:child_process';
import { basename, join } from 'node:path';
import { platform } from 'node:process';
import type { Workspace } from '@rasm/testing/nx';
import { Option, Schema } from 'effect';
import { describe, expect } from 'vitest';
import { it as base } from '#/analyzer';

// --- [TYPES] ---------------------------------------------------------------------------

interface Run {
    readonly targets?: readonly string[];
    readonly set?: readonly string[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const REPOSITORY = join(import.meta.dirname, '../../../../..');
const HOSTED = new Map<NodeJS.Platform, string>([
    ['darwin', 'macOS'],
    ['win32', 'Windows'],
]).get(platform);
const UNHOSTED = 'Browser';
const COPY = { targets: ['BuildOnlySettings', 'ResolveReferencedNativeAssets'] };
const DSYM = 'build/libnative.dylib.dSYM/Contents';

// --- [MODELS] --------------------------------------------------------------------------

const Answer = Schema.fromJsonString(Schema.Struct({ Items: Schema.Record(Schema.String, Schema.Array(Schema.Record(Schema.String, Schema.String))) })).annotate({ description: 'What msbuild -getItem prints, each item with its metadata' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const importing = (folder: string) => ({
    'Directory.Build.props': `<Project>\n  <Import Project="${join(REPOSITORY, folder, 'Directory.Build.props')}" />\n  <PropertyGroup>\n    <ArtifactsPath>$(MSBuildThisFileDirectory).artifacts</ArtifactsPath>\n    <RunAnalyzers>false</RunAnalyzers>\n  </PropertyGroup>\n</Project>\n`,
    'Directory.Build.targets': `<Project>\n  <Import Project="${join(REPOSITORY, folder, 'Directory.Build.targets')}" />\n</Project>\n`,
});

const project = (name: string, ...elements: readonly string[]) => ({ [`${name}/${name}.csproj`]: `<Project Sdk="Microsoft.NET.Sdk">\n${elements.map((element) => `  <ItemGroup>${element}</ItemGroup>\n`).join('')}</Project>\n` });

const reference = (name: string, metadata = '') => `<ProjectReference Include="../${name}/${name}.csproj" ${metadata} />`;

const asset = (file: string, identifier: string, member: string) => `<NativeAsset Include="$(MSBuildProjectDirectory)/build/${file}" RuntimeIdentifier="${identifier}" NxImplicitDependency="${member}" />`;

const supported = (...names: readonly string[]) => ['<SupportedPlatform Remove="@(SupportedPlatform)" />', ...names.map((name) => `<SupportedPlatform Include="${name}" />`)].join('');

const argv = (name: string, { targets = [], set = [] }: Run) => ['msbuild', `${name}/${name}.csproj`, '-nologo', ...(targets.length > 0 ? [`-t:${targets.join(';')}`] : []), ...set.map((property) => `-p:${property}`)];

const items = (workspace: Workspace, name: string, item: string, run: Run = {}) => {
    const printed = execFileSync(...workspace.spawned('dotnet', [...argv(name, run), `-getItem:${item}`], { encoding: 'utf-8' }));
    return Option.getOrThrow(Schema.decodeOption(Answer)(printed)).Items[item] ?? [];
};

const files = (workspace: Workspace, name: string, run: Run) =>
    items(workspace, name, 'ReferenceCopyLocalPaths', run)
        .map(({ DestinationSubDirectory = '', Filename = '', Extension = '' }) => `${DestinationSubDirectory.replaceAll('\\', '/')}${Filename}${Extension}`)
        .toSorted();

const build = (workspace: Workspace, name: string, run: Run) => {
    const { status, stdout } = spawnSync(...workspace.spawned('dotnet', argv(name, run), { encoding: 'utf-8' }));
    return { status, stdout };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = base.extend('written', { scope: 'file' }, ({ fileWorkspace }) =>
    fileWorkspace.write({
        ...importing(''),
        ...project('Native', asset('libnative.dylib', 'osx-arm64', 'native-mac'), asset('native.dll', 'win-x64', 'native-win')),
        ...project('Middle', reference('Native')),
        ...project('App', reference('Middle')),
        ...project('Diamond', reference('Middle'), reference('Native')),
        ...project('Ordered', reference('Native', 'ReferenceOutputAssembly="false"')),
        ...project('Private', reference('Native', 'Private="false"')),
        ...project('Unbuilt', reference('Native', 'BuildReference="false"')),
        ...project('Host', asset('host.bin', '$(NETCoreSdkRuntimeIdentifier)', 'native-host'), asset('foreign.bin', 'freebsd-x64', 'native-foreign')),
        ...project('HostApp', reference('Host')),
        ...project('Packed', asset('host.bin', '$(NETCoreSdkRuntimeIdentifier)', 'native-host')),
        ...project('Foreign', asset('foreign.bin', 'freebsd-x64', 'native-foreign')),
        ...project('Absent', asset('absent.bin', '$(NETCoreSdkRuntimeIdentifier)', 'native-absent')),
        ...project('AbsentApp', reference('Absent')),
        ...project('Plain'),
        ...project('PlainApp', reference('Plain')),
        'Native/build/libnative.dylib': '',
        [`Native/${DSYM}/Info.plist`]: '',
        [`Native/${DSYM}/Resources/DWARF/libnative.dylib`]: '',
        'Native/build/native.dll': '',
        'Host/build/host.bin': '',
        'Host/build/foreign.bin': '',
        'Packed/build/host.bin': '',
        'Foreign/build/foreign.bin': '',
        ...project('Hosted', supported(HOSTED ?? 'Linux')),
        ...project('Unhosted', supported(UNHOSTED)),
        ...project('Unstated', supported()),
        ...project('Linked', supported(UNHOSTED)),
        'Outside/Outside.csproj': '<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <ImportDirectoryBuildTargets>false</ImportDirectoryBuildTargets>\n  </PropertyGroup>\n</Project>\n',
        ...project('Tests', ...['Hosted', 'Unhosted', 'Unstated', 'Plain', 'Outside'].map((name) => reference(name, 'ReferenceOutputAssembly="false"')), reference('Linked')),
        ...project('Mac', '<SupportedPlatform Remove="Windows" />'),
    }),
);

describe('native assets a project references', () => {
    it.for([
        { identifier: 'osx-arm64', copied: ['libnative.dylib'] },
        { identifier: 'win-x64', copied: ['native.dll'] },
        { identifier: 'linux-x64', copied: [] },
    ])('reach a build for $identifier through every project between, as $copied', ({ identifier, copied }, { written }) => {
        expect(files(written, 'App', { ...COPY, set: ['DebugSymbols=false', `RuntimeIdentifier=${identifier}`] })).toStrictEqual(copied);
    });

    it('reach a build naming no runtime as those of the SDK runtime', ({ written }) => {
        expect(files(written, 'HostApp', COPY)).toStrictEqual(['host.bin']);
    });

    it('reach a project once that references them both directly and through another', ({ written }) => {
        expect(files(written, 'Diamond', { ...COPY, set: ['RuntimeIdentifier=win-x64'] })).toStrictEqual(['native.dll']);
    });

    it.for(['Ordered', 'Private', 'Unbuilt'])('reach no project whose reference copies nothing, %s', (name, { written }) => {
        expect(files(written, name, { ...COPY, set: ['RuntimeIdentifier=win-x64'] })).toStrictEqual([]);
    });

    it('reach no design-time build', ({ written }) => {
        expect(files(written, 'App', { targets: ['ResolveReferencedNativeAssets'], set: ['RuntimeIdentifier=win-x64'] })).toStrictEqual([]);
    });

    it.for(['Plain', 'PlainApp'])('reach %s, which no native asset serves, as none, with no error', (name, { written }) => {
        expect([files(written, name, COPY), build(written, name, COPY).status]).toStrictEqual([[], 0]);
    });

    it('refuse a build of a runtime whose file is absent, naming the target that writes it', ({ written }) => {
        const { status, stdout } = build(written, 'AbsentApp', COPY);

        expect([status, /AbsentApp lacks \S+absent\.bin, which nx build--cmake native-absent writes/u.test(stdout)]).toStrictEqual([1, true]);
    });

    it('leave an absent file of another runtime unread', ({ written }) => {
        expect(build(written, 'AbsentApp', { ...COPY, set: ['RuntimeIdentifier=freebsd-x64'] }).status).toBe(0);
    });

    it.for([
        { symbols: 'true', copied: ['libnative.dylib', 'libnative.dylib.dSYM/Contents/Info.plist', 'libnative.dylib.dSYM/Contents/Resources/DWARF/libnative.dylib'] },
        { symbols: 'false', copied: ['libnative.dylib'] },
    ])('reach a build with DebugSymbols $symbols beside their dSYM folder or alone, $copied', ({ symbols, copied }, { written }) => {
        expect(files(written, 'App', { ...COPY, set: ['RuntimeIdentifier=osx-arm64', `DebugSymbols=${symbols}`] })).toStrictEqual(copied);
    });

    it('with no dSYM folder reach a build with DebugSymbols alone', ({ written }) => {
        expect(files(written, 'App', { ...COPY, set: ['RuntimeIdentifier=win-x64', 'DebugSymbols=true'] })).toStrictEqual(['native.dll']);
    });
});

describe('native assets a project states', () => {
    it.for([
        { name: 'Host', members: ['native-host'] },
        { name: 'Foreign', members: [] },
        { name: 'Plain', members: [] },
    ])('draw an Nx edge of $name to the members its building runtime needs alone, $members', ({ name, members }, { written }) => {
        expect(items(written, name, 'NxImplicitDependency').map(({ Identity }) => Identity)).toStrictEqual(members);
    });

    it('pack under the runtime folder of the building host', ({ written }) => {
        const [{ Filename = '', PackagePath = '', RuntimeIdentifier = '' } = {}, ...others] = items(written, 'Packed', 'TfmSpecificPackageFile', { targets: ['PackNativeAssets'] });

        expect([Filename, PackagePath, others]).toStrictEqual(['host', `runtimes/${RuntimeIdentifier}/native/`, []]);
    });

    it('pack nothing from a project stating none, with no error', ({ written }) => {
        expect([items(written, 'Plain', 'TfmSpecificPackageFile', { targets: ['PackNativeAssets'] }), build(written, 'Plain', { targets: ['PackNativeAssets'] }).status]).toStrictEqual([[], 0]);
    });

    it.for([
        { name: 'Foreign', case: 'an asset of a runtime the host does not build', text: /Foreign packs foreign\.bin for freebsd-x64, which a \S+ host does not build/u },
        { name: 'Absent', case: 'an asset whose file is absent', text: /Absent lacks \S+absent\.bin, which nx build--cmake native-absent writes/u },
    ])('refuse to pack $case', ({ name, text }, { written }) => {
        const { status, stdout } = build(written, name, { targets: ['PackNativeAssets'] });

        expect([status, text.test(stdout)]).toStrictEqual([1, true]);
    });
});

describe('build-only references', () => {
    it('drop a project supporting platforms other than the building one, and keep one supporting it, one stating none, one answering none, and each linked one', ({ written }) => {
        const kept = items(written, 'Tests', 'ProjectReference', { targets: ['RemoveUnsupportedProjectReferences'] }).map(({ Filename }) => Filename);

        expect(kept.toSorted()).toStrictEqual(['Hosted', 'Linked', 'Outside', 'Plain', 'Unstated']);
    });

    it('stay whole before the target runs, so evaluation alone names every reference', ({ written }) => {
        expect(items(written, 'Tests', 'ProjectReference').map(({ Filename }) => Filename)).toContain('Unhosted');
    });
});

describe('platforms of a Rhino host project', () => {
    it.for([
        { name: 'Plain', set: ['RhinoHost=true'], platforms: ['Windows', 'macOS'] },
        { name: 'Mac', set: ['RhinoHost=true'], platforms: ['macOS'] },
        { name: 'Plain', set: [], platforms: ['Linux', 'Windows', 'macOS'] },
        { name: 'Mac', set: [], platforms: ['Linux', 'macOS'] },
    ])('are those $name supports that Rhino runs on where $set holds, $platforms', ({ name, set, platforms }, { written }) => {
        expect(
            items(written, name, 'SupportedPlatform', { set })
                .map(({ Identity }) => Identity)
                .toSorted(),
        ).toStrictEqual(platforms);
    });
});

describe('RUI writer of a Rhino plug-in', () => {
    it('builds for no runtime, so a plug-in built for one runs the writer a plug-in built for none runs', ({ workspace }) => {
        workspace.write({ ...importing('products/apps/rhino'), ...project('PlugIn') });
        const asked = (...set: readonly string[]) => items(workspace, 'PlugIn', 'RuiWriter', { targets: ['ResolveProjectReferences'], set: ['BuildProjectReferences=false', ...set] }).map(({ FullPath = '' }) => FullPath);

        const [plain, specific] = [asked(), asked('RuntimeIdentifier=osx-arm64', 'SelfContained=false')];

        expect([plain.map((file) => basename(file)), specific]).toStrictEqual([platform === 'linux' ? [] : ['Rasm.Rhino.Rui.dll'], plain]);
    });
});
