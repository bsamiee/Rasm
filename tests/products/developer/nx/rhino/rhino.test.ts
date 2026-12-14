import { once } from 'node:events';
import { readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { join } from 'node:path';
import { FsTree, flushChanges } from '@nx/devkit/internal';
import plugin from '@rasm/nx-rhino';
import { installYak } from '@rasm/nx-rhino/executors/install/executor';
import { packYak } from '@rasm/nx-rhino/executors/pack/executor';
import RhinoVersionActions from '@rasm/nx-rhino/version-actions';
import { refused } from '@rasm/testing/nx/refused';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Effect, Formatter, Record, Schema } from 'effect';
import { Yaml } from 'effect/encoding';
import { describe, expect, onTestFinished, vi } from 'vitest';

vi.mock(import('node:process'), async (actual) => ({
    ...(await actual()),
    get platform() {
        return host.platform;
    },
}));

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;
const host = vi.hoisted((): { platform: NodeJS.Platform } => ({ platform: 'darwin' }));
const CSPROJ = ({ version, targetExt = '.rhp', extra = '' }: { readonly version?: string; readonly targetExt?: string; readonly extra?: string } = {}) =>
    `<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n    <TargetExt>${targetExt}</TargetExt>\n    <IsPublishable>true</IsPublishable>\n${version === undefined ? '' : `    <Version>${version}</Version>\n`}  </PropertyGroup>\n${extra}</Project>\n`;

// --- [MODELS] --------------------------------------------------------------------------

const Workflow = Schema.Struct({ jobs: Schema.Struct({ packages: Schema.Struct({ steps: Schema.Array(Schema.Struct({ run: Schema.optionalKey(Schema.String), env: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) })) }) }) });
const PublishOptions = Schema.Struct({ commands: Schema.Array(Schema.Union([Schema.String, Schema.Array(Schema.String)])), credentials: Schema.Array(Schema.String) });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Yak and Rhino target inference', () => {
    it.for([
        { platforms: '<ItemGroup><SupportedPlatform Remove="@(SupportedPlatform)" /><SupportedPlatform Include="macOS" /></ItemGroup>', expected: 'mac', metadataPlatforms: ['darwin'] },
        { platforms: '', expected: 'any', metadataPlatforms: undefined },
    ])('derives Yak --platform ($expected) and metadata.platforms from MSBuild SupportedPlatform', async ({ platforms, expected, metadataPlatforms }, { workspace }) => {
        host.platform = 'darwin';
        const graph = await workspace
            .write({
                'apps/Arches/Arches.csproj': CSPROJ({ version: '0.1.0', extra: platforms }),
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
            platforms: metadataPlatforms,
            tags: ['release'],
            packPlatform: expected,
            packTech: ['yak'],
            installName: 'Arches',
            publish: { commands: [['yak', 'push', '{args.file}']], credentials: ['YAK_TOKEN'] },
            publishTech: ['yak'],
            hasAttach: true,
        });
    });

    it('inherits TargetExt and RhinoHost from ancestor Directory.Build.props and honors custom options', async ({ workspace }) => {
        host.platform = 'darwin';
        const graph = await workspace
            .write({
                'products/apps/rhino/Directory.Build.props': '<Project><PropertyGroup><RhinoHost>true</RhinoHost><TargetExt>.rhp</TargetExt><IsPublishable>true</IsPublishable></PropertyGroup></Project>\n',
                'products/apps/rhino/Arches/Arches.csproj': '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><Version>0.1.0</Version></PropertyGroup><ItemGroup><SupportedPlatform Remove="Windows" /></ItemGroup></Project>\n',
            })
            .graph(plugin, {
                packTargetName: 'bundle',
                installTargetName: 'deploy-local',
                outputPath: '.artifacts/yak/{projectName}/{version}',
                source: 'out/publish',
                yakCredential: 'RHINO_PACKAGE_TOKEN',
                yakSource: 'https://yak.example.test',
            });
        const targets = graph.nodes['Arches']?.data.targets ?? {};
        const pack = Schema.decodeUnknownSync(packYak.options)(targets['bundle']?.options);
        const publish = Schema.decodeUnknownSync(PublishOptions)(targets['nx-release-publish']?.options);

        expect({
            pack,
            installDeps: targets['deploy-local']?.dependsOn,
            publish,
            versionOptions: graph.nodes['Arches']?.data.release?.version?.versionActionsOptions,
        }).toStrictEqual({
            pack: { source: 'out/publish', outputPath: '.artifacts/yak/Arches/0.1.0', platform: 'mac', outputs: ['.artifacts/yak/Arches/0.1.0/*.yak'] },
            installDeps: ['bundle'],
            publish: { commands: ['YAK_TOKEN="$RHINO_PACKAGE_TOKEN" yak push {args.file} --source https://yak.example.test'], credentials: ['RHINO_PACKAGE_TOKEN'] },
            versionOptions: { manifests: ['Arches.csproj'], source: 'https://yak.example.test' },
        });

        await expect(workspace.graph(plugin, { yakCredential: 'BAD NAME' })).rejects.toSatisfy(refused(Schema.TaggedStruct('SchemaError', { stack: Schema.String.check(Schema.isPattern(/yakCredential/u)) })));
    });

    it('infers Rhino host metadata and overlays Rhino host test and benchmark target settings', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'tests/rhino/Directory.Build.props': '<Project><Import Project="$(RepositoryRoot)tests/support/dotnet/RhinoHost/RhinoHost.props" /></Project>\n',
                'tests/rhino/Suite/Suite.Tests.csproj': '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFramework>net10.0</TargetFramework></PropertyGroup></Project>\n',
                'tests/rhino/Suite/project.json': Formatter.formatJson({ name: 'Suite.Tests', targets: { 'test-host': { executor: '@rasm/nx-dotnet:test' } } }),
                'tests/rhino/Bench/Suite.Benchmarks.csproj': '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFramework>net10.0</TargetFramework></PropertyGroup></Project>\n',
                'tests/rhino/Bench/project.json': Formatter.formatJson({ name: 'Suite.Benchmarks', targets: { bench: { executor: '@rasm/nx-dotnet:bench', options: { project: 'tests/rhino/Bench/Suite.Benchmarks.csproj' } } } }),
            })
            .graph(plugin);
        const suiteHost: unknown = graph.nodes['Suite.Tests']?.data.metadata?.['host'];
        const benchHost: unknown = graph.nodes['Suite.Benchmarks']?.data.metadata?.['host'];

        expect({
            suiteHost,
            suiteTarget: graph.nodes['Suite.Tests']?.data.targets?.['test-host'],
            benchHost,
            benchTags: graph.nodes['Suite.Benchmarks']?.data.tags,
            benchTarget: graph.nodes['Suite.Benchmarks']?.data.targets?.['bench'],
        }).toMatchObject({
            suiteHost: 'rhino',
            suiteTarget: { executor: '@rasm/nx-dotnet:test', cache: false, parallelism: false },
            benchHost: 'rhino',
            benchTags: [],
            benchTarget: { executor: '@rasm/nx-dotnet:bench', parallelism: false, options: { project: 'tests/rhino/Bench/Suite.Benchmarks.csproj', benchHost: 'rhino' } },
        });
    });

    it('matches the YAK_TOKEN credential configured in the release workflow', async ({ workspace }) => {
        const workflow = Effect.fromResult(Yaml.parse(readFileSync(new URL('../../../../../.github/workflows/release.yml', import.meta.url), 'utf-8')));
        const {
            jobs: { packages },
        } = await workflow.pipe(Effect.flatMap(Schema.decodeUnknownEffect(Workflow)), Effect.runPromise);
        const publishing = packages.steps.filter(({ run }) => run !== undefined && /\bnx run-many --targets=nx-release-publish\b/u.test(run));
        const graph = await workspace.write({ 'apps/Arches/Arches.csproj': CSPROJ({ version: '0.1.0' }) }).graph(plugin);
        const { credentials } = Schema.decodeUnknownSync(PublishOptions)(graph.nodes['Arches']?.data.targets?.['nx-release-publish']?.options);

        expect(credentials).toStrictEqual(['YAK_TOKEN']);
        expect(publishing.length).toBeGreaterThan(0);
        expect(publishing.every(({ env = {} }) => credentials.every((name) => Record.has(env, name)))).toBe(true);
    });
});

describe('pack and install executors', () => {
    it('stages publish files excluding earlier .yak archives, forwards --platform, and replaces earlier archives in outputPath', async ({ workspace }) => {
        host.platform = 'darwin';
        const log = join(workspace.root, 'yak.log');
        Workspace.prependPath(join(workspace.root, '.bin'), {
            yak: `printf '%s\\n' "$@" > '${log}'\ncontents=$(find . -type f | sort)\nprintf '%s\\n' "$contents" > arches-0.1.0-rh9_0-mac.yak`,
        });
        const graph = await workspace
            .install(import.meta.resolve('@rasm/nx-rhino/package.json'))
            .write({
                'apps/Arches/Arches.csproj': CSPROJ({ version: '0.1.0', extra: '<ItemGroup><SupportedPlatform Remove="@(SupportedPlatform)" /><SupportedPlatform Include="macOS" /></ItemGroup>' }),
                'out/publish/manifest.yml': "name: Arches\nversion: 0.1.0\nauthors:\n- Suite\ndescription: 'Rhino arches plug-in'\n",
                'out/publish/Arches.rhp': 'plugin binary',
                'out/publish/old-0.0.1-mac.yak': 'ignored stale archive in publish dir',
                'out/package/arches-0.0.9-rh9_0-mac.yak': 'earlier archive',
                'out/package/arches-studio-0.1.0-rh9_0-mac.yak': 'different package',
                'out/package/notes.txt': 'kept sibling',
            })
            .graph(plugin, { outputPath: 'out/package', source: 'out/publish' });

        await expect(workspace.execute(packYak, { graph, project: 'Arches', target: 'pack' })).resolves.toStrictEqual({ success: true });

        expect({
            args: readFileSync(log, 'utf-8').trim().split('\n'),
            staged: readFileSync(join(workspace.root, 'out/package/arches-0.1.0-rh9_0-mac.yak'), 'utf-8').trim().split('\n').toSorted(),
            notes: readFileSync(join(workspace.root, 'out/package/notes.txt'), 'utf-8'),
            remaining: [...workspace.files()].filter((file) => file.startsWith('out/package/')).toSorted(),
        }).toStrictEqual({
            args: ['build', '--platform', 'mac'],
            staged: ['./Arches.rhp', './manifest.yml'],
            notes: 'kept sibling',
            remaining: ['out/package/arches-0.1.0-rh9_0-mac.yak', 'out/package/arches-studio-0.1.0-rh9_0-mac.yak', 'out/package/notes.txt'],
        });
    });

    it('infers publish directory from build dependentTasksOutputFiles when source is omitted', async ({ workspace }) => {
        host.platform = 'darwin';
        Workspace.prependPath(join(workspace.root, '.bin'), {
            yak: 'contents=$(find . -type f | sort)\nprintf "%s\\n" "$contents" > marker-1.2.3-any-any.yak',
        });
        const graph = await workspace
            .install(import.meta.resolve('@rasm/nx-rhino/package.json'))
            .write({
                'rhino/Marker.csproj': CSPROJ(),
                'rhino/project.json': Formatter.formatJson({ name: 'Marker', targets: { build: { executor: 'nx:noop', outputs: ['{workspaceRoot}/out/publish'] } } }),
                'out/publish/manifest.yml': "name: Marker\nversion: 1.2.3\nauthors:\n- Suite\ndescription: 'Marks points'\n",
                'out/publish/Marker.rhp': 'plugin binary',
            })
            .graph(plugin, { outputPath: 'out/package' });

        await expect(workspace.execute(packYak, { graph, project: 'Marker', target: 'pack' })).resolves.toStrictEqual({ success: true });

        expect(readFileSync(join(workspace.root, 'out/package/marker-1.2.3-any-any.yak'), 'utf-8').trim().split('\n').toSorted()).toStrictEqual(['./Marker.rhp', './manifest.yml']);
    });

    it('installs from the Yak output directory in a single package manager call on darwin and refuses linux', async ({ workspace }) => {
        host.platform = 'darwin';
        const log = join(workspace.root, 'install.log');
        const support = 'Library/Application Support';
        const archive = 'out/package/arch-tools-0.1.0-rh9_0-mac.yak';
        const manifest = 'name: Arch-Tools\nversion: 0.1.0\nauthors:\n- Suite\ndescription: Rhino arches plug-in\n';
        const packageRoot = `${support}/packages/arch-tools/`;
        vi.stubEnv('HOME', workspace.root);
        vi.stubEnv('CFFIXED_USER_HOME', workspace.root);
        Workspace.prependPath(join(workspace.root, '.bin'), {
            yak: `set -e\nprintf '%s\\n' "$PWD" "$*" >> '${log}'\ntest "$HOME" = "$CFFIXED_USER_HOME"\ntest -d "$HOME/${support}"\npackage="$HOME/${support}/packages/Arch-Tools"\nmkdir -p "$package/0.1.0"\nprintf '0.1.0\\n' > "$package/manifest.txt"\nprintf '%s' '${manifest}' > "$package/0.1.0/manifest.yml"`,
        });
        workspace.install(import.meta.resolve('@rasm/nx-rhino/package.json')).write({
            'apps/Arches/Arches.csproj': CSPROJ({ version: '0.1.0' }),
            [`${packageRoot}0.1.0/old.rhp`]: 'obsolete',
        });
        await workspace.zip(archive, { 'manifest.yml': manifest });
        const graph = await workspace.graph(plugin, { outputPath: 'out/package', source: 'out/publish' });

        await expect(workspace.execute(installYak, { graph, project: 'Arches', target: 'install' })).resolves.toStrictEqual({ success: true });
        expect(readFileSync(log, 'utf-8').trim().split('\n')).toStrictEqual([join(workspace.root, 'out/package'), 'install ./arch-tools-0.1.0-rh9_0-mac.yak']);
        expect([...workspace.files()].filter((path) => path.startsWith(packageRoot)).toSorted()).toStrictEqual([`${packageRoot}0.1.0/manifest.yml`, `${packageRoot}manifest.txt`]);

        host.platform = 'linux';

        await expect(workspace.execute(installYak, { graph, project: 'Arches', target: 'install' })).rejects.toThrow(/darwin or win32, not linux/u);
    });
});

describe(RhinoVersionActions, () => {
    it('reads and writes Version in .csproj and reads published Yak distributions from the Yak HTTP API', async ({ workspace }) => {
        host.platform = 'darwin';
        const routes = new Map([
            [
                '/versions/Arches',
                Formatter.formatJson([
                    { version: '0.1.0', distributions: [{ filename: 'arches-0.1.0-rh9_0-mac.yak' }] },
                    { version: '0.2.0-alpha.2', distributions: [{ filename: 'arches-0.2.0-alpha.2-rh9_0-mac.yak' }] },
                ]),
            ],
        ]);
        const server = createServer((request, response) => {
            const body = routes.get(request.url ?? '');
            response.writeHead(body === undefined ? 404 : 200, { 'content-type': 'application/json' }).end(body);
        }).listen(0, '127.0.0.1');
        onTestFinished(() => {
            const closed = server.listening ? server[Symbol.asyncDispose]() : Promise.resolve();
            server.closeAllConnections();
            return closed;
        });
        await once(server, 'listening');
        const { port } = await Schema.decodeUnknownPromise(Schema.Struct({ port: Schema.Int }))(server.address());
        const source = `http://127.0.0.1:${port}`;
        const graph = await workspace
            .write({
                'apps/Arches/Arches.csproj': `\uFEFF${CSPROJ({ version: '0.2.0-alpha.2' })}`,
                'apps/Missing/Missing.csproj': CSPROJ({ version: '0.1.0' }),
            })
            .graph(plugin, { yakSource: `${source}///` });
        const tree = new FsTree(workspace.root, false);
        const arches = await Workspace.versionActions(RhinoVersionActions, { tree, graph, project: 'Arches' });
        const missing = await Workspace.versionActions(RhinoVersionActions, { tree, graph, project: 'Missing' });
        const [disk, latest, matchedFile, unmatchedFile, notFound] = await Promise.all([
            arches.readCurrentVersionFromSourceManifest(tree),
            arches.readCurrentVersionFromRegistry(tree, {}),
            arches.readCurrentVersionFromRegistry(tree, { file: String.raw`out\ARCHES-0.1.0-RH9_0-MAC.YAK` }),
            arches.readCurrentVersionFromRegistry(tree, { file: 'out/arches-0.1.0-rh9_0-win.yak' }),
            missing.readCurrentVersionFromRegistry(tree, {}),
        ]);
        await arches.updateProjectVersion(tree, '0.3.0');
        flushChanges(workspace.root, tree.listChanges());

        expect({
            disk: disk?.currentVersion,
            written: readFileSync(join(workspace.root, 'apps/Arches/Arches.csproj'), 'utf-8').includes('<Version>0.3.0</Version>'),
            latest: latest?.currentVersion,
            matchedFile: matchedFile?.currentVersion,
            unmatchedFile,
            notFound,
        }).toStrictEqual({
            disk: '0.2.0-alpha.2',
            written: true,
            latest: '0.2.0-alpha.2',
            matchedFile: '0.1.0',
            unmatchedFile: null,
            notFound: null,
        });
    });
});
