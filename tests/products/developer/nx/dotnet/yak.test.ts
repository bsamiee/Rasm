import { once } from 'node:events';
import { readFileSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { join } from 'node:path';
import { FsTree } from '@nx/devkit/internal';
import plugin from '@rasm/nx-dotnet';
import { installYak } from '@rasm/nx-dotnet/executors/install-yak/executor';
import { packYak } from '@rasm/nx-dotnet/executors/pack-yak/executor';
import DotnetVersionActions from '@rasm/nx-dotnet/version-actions';
import { refused } from '@rasm/testing/nx/refused';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Effect, Formatter, Option, Record, Schema, Stream } from 'effect';
import { Yaml, Zip } from 'effect/encoding';
import { describe, expect, onTestFinished, vi } from 'vitest';
import { test } from '#/analyzer';

vi.mock(import('node:process'), async (actual) => ({
    ...(await actual()),
    get platform() {
        return host.platform;
    },
}));

// --- [CONSTANTS] -----------------------------------------------------------------------

const host = vi.hoisted((): { platform: NodeJS.Platform } => ({ platform: 'darwin' }));
const CSPROJ = (version?: string) => `<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net9.0</TargetFramework>\n${version === undefined ? '' : `    <Version>${version}</Version>\n`}  </PropertyGroup>\n</Project>\n`;

// --- [MODELS] --------------------------------------------------------------------------

const Workflow = Schema.Struct({ jobs: Schema.Record(Schema.String, Schema.Struct({ steps: Schema.Array(Schema.Struct({ run: Schema.optionalKey(Schema.String), env: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) })) })) });
const PublishOptions = Schema.Struct({ commands: Schema.Array(Schema.String), credentials: Schema.Array(Schema.String) });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Yak target inference', () => {
    test.for([
        { platforms: ['macOS'], expected: 'mac', metadataPlatforms: ['darwin'] },
        { platforms: ['macOS', 'Windows', 'Linux'], expected: 'any', metadataPlatforms: undefined },
    ])('derives Yak --platform ($expected) and metadata.platforms from MSBuild SupportedPlatform ($platforms)', async ({ platforms, expected, metadataPlatforms }, { workspace, report }) => {
        host.platform = 'darwin';
        const graph = await workspace
            .write({
                'apps/Arches/Arches.csproj': CSPROJ('0.1.0'),
                ...report({
                    'apps/Arches/Arches.csproj': {
                        publishable: true,
                        versioned: true,
                        targetExt: '.rhp',
                        platforms,
                        evaluated: { configuration: 'Release', outputs: ['out/bin'], published: ['out/publish'], packed: 'out/package' },
                    },
                }),
            })
            .graph(plugin);
        const target = graph.nodes['Arches']?.data.targets;
        const packOptions = Schema.decodeUnknownSync(packYak.options)(target?.['pack']?.options);
        const installOptions = Schema.decodeUnknownSync(installYak.options)(target?.['install']?.options);
        const publishOptions = Schema.decodeUnknownSync(PublishOptions)(target?.['nx-release-publish']?.options);
        const declaredPlatforms: unknown = graph.nodes['Arches']?.data.metadata?.['platforms'];

        expect({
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
            technologies: ['dotnet', 'C#', 'yak'],
            platforms: metadataPlatforms,
            tags: ['release'],
            packPlatform: expected,
            packTech: ['yak'],
            installName: 'Arches',
            publish: { commands: ['yak push {args.file}'], credentials: ['YAK_TOKEN'] },
            publishTech: ['yak'],
            hasAttach: true,
        });
    });

    test('honors custom yakCredential, yakSource, yakOutputPath, and *TargetName options', async ({ workspace, report }) => {
        host.platform = 'darwin';
        const graph = await workspace
            .write({
                'apps/Arches/Arches.csproj': CSPROJ('0.1.0'),
                ...report({
                    'apps/Arches/Arches.csproj': {
                        publishable: true,
                        versioned: true,
                        targetExt: '.rhp',
                        platforms: ['macOS'],
                        evaluated: { configuration: 'Release', published: ['out/publish'] },
                    },
                }),
            })
            .graph(plugin, {
                packTargetName: 'bundle',
                installTargetName: 'deploy-local',
                yakOutputPath: '.artifacts/yak/{projectName}',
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
            pack: { source: 'out/publish', outputPath: '.artifacts/yak/Arches', platform: 'mac', outputs: ['.artifacts/yak/Arches/*.yak'] },
            installDeps: ['bundle'],
            publish: { commands: ['YAK_TOKEN="$RHINO_PACKAGE_TOKEN" yak push {args.file} --source https://yak.example.test'], credentials: ['RHINO_PACKAGE_TOKEN'] },
            versionOptions: { manifests: ['Arches.csproj'], releases: [], yak: { source: 'https://yak.example.test' } },
        });

        await expect(workspace.graph(plugin, { yakCredential: 'BAD NAME' })).rejects.toSatisfy(refused(Schema.TaggedStruct('SchemaError', { stack: Schema.String.check(Schema.isPattern(/yakCredential/u)) })));
    });

    test('matches the YAK_TOKEN credential configured in the release workflow', async ({ workspace, report }) => {
        const workflow = Effect.fromResult(Yaml.parse(readFileSync(new URL('../../../../../.github/workflows/release.yml', import.meta.url), 'utf-8')));
        const { jobs } = await workflow.pipe(Effect.flatMap(Schema.decodeUnknownEffect(Workflow)), Effect.runPromise);
        const variables = new Set(
            Record.values(jobs)
                .flatMap(({ steps }) => steps)
                .filter(({ run }) => run?.startsWith('nx run-many --targets=nx-release-publish'))
                .flatMap(({ env = {} }) => Record.keys(env)),
        );
        const graph = await workspace
            .write({
                'apps/Arches/Arches.csproj': CSPROJ('0.1.0'),
                ...report({ 'apps/Arches/Arches.csproj': { publishable: true, versioned: true, targetExt: '.rhp', platforms: ['macOS'] } }),
            })
            .graph(plugin);
        const credentials = Option.match(Schema.decodeUnknownOption(PublishOptions)(graph.nodes['Arches']?.data.targets?.['nx-release-publish']?.options), { onNone: () => [], onSome: (parsed) => parsed.credentials });

        expect(credentials).toStrictEqual(['YAK_TOKEN']);
        expect(credentials.every((name) => variables.has(name))).toBe(true);
    });
});

describe('yak-pack and yak-install executors', () => {
    test('stages publish files excluding earlier .yak archives, forwards --platform, and replaces earlier archives in outputPath', async ({ workspace, report }) => {
        host.platform = 'darwin';
        const log = join(workspace.root, 'yak.log');
        Workspace.prependPath(join(workspace.root, '.bin'), {
            yak: `printf '%s\\n' "$@" > '${log}'\ncontents=$(find . -type f | sort)\nprintf '%s\\n' "$contents" > arches-0.1.0-rh9_0-mac.yak`,
        });
        const graph = await workspace
            .write({
                'apps/Arches/Arches.csproj': CSPROJ('0.1.0'),
                'out/publish/manifest.yml': "name: Arches\nversion: 0.1.0\nauthors:\n- Suite\ndescription: 'Rhino arches plug-in'\n",
                'out/publish/Arches.rhp': 'plugin binary',
                'out/publish/old-0.0.1-mac.yak': 'ignored stale archive in publish dir',
                'out/package/arches-0.0.9-rh9_0-mac.yak': 'earlier archive',
                'out/package/arches-studio-0.1.0-rh9_0-mac.yak': 'different package',
                'out/package/notes.txt': 'kept sibling',
                ...report({ 'apps/Arches/Arches.csproj': { publishable: true, versioned: true, targetExt: '.rhp', platforms: ['macOS'], evaluated: { configuration: 'Release', published: ['out/publish'], packed: 'out/package' } } }),
            })
            .graph(plugin);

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

    test('replaces an earlier archive when source and outputPath are the same folder and requests the any platform', async ({ workspace, report }) => {
        host.platform = 'darwin';
        const log = join(workspace.root, 'yak.log');
        Workspace.prependPath(join(workspace.root, '.bin'), {
            yak: `printf '%s\\n' "$@" > '${log}'\ncontents=$(find . -type f | sort)\nprintf '%s\\n' "$contents" > marker-1.2.3-any-any.yak`,
        });
        const graph = await workspace
            .write({
                'rhino/Marker.csproj': CSPROJ(),
                'rhino/manifest.yml': "name: Marker\nversion: 1.2.3\nauthors:\n- Suite\ndescription: 'Marks points'\n",
                'rhino/marker-1.2.2-any-any.yak': 'earlier archive',
                ...report({ 'rhino/Marker.csproj': { publishable: true, targetExt: '.rhp', evaluated: { configuration: 'Release', published: ['rhino'], packed: 'rhino' } } }),
            })
            .graph(plugin);

        await expect(workspace.execute(packYak, { graph, project: 'Marker', target: 'pack' })).resolves.toStrictEqual({ success: true });

        expect({
            args: readFileSync(log, 'utf-8').trim().split('\n'),
            staged: readFileSync(join(workspace.root, 'rhino/marker-1.2.3-any-any.yak'), 'utf-8').trim().split('\n').toSorted(),
            archives: [...workspace.files()].filter((file) => file.endsWith('.yak')),
        }).toStrictEqual({
            args: ['build', '--platform', 'any'],
            staged: ['./Marker.csproj', './manifest.yml'],
            archives: ['rhino/marker-1.2.3-any-any.yak'],
        });
    });

    test('installs from the Yak output directory in a single package manager call on darwin and refuses linux', async ({ workspace, report }) => {
        host.platform = 'darwin';
        const log = join(workspace.root, 'install.log');
        const support = 'Library/Application Support';
        const archive = 'out/package/arch-tools-0.1.0-rh9_0-mac.yak';
        const manifest = 'name: Arch-Tools\nversion: 0.1.0\nauthors:\n- Suite\ndescription: Rhino arches plug-in\n';
        const packageRoot = `${support}/packages/arch-tools/`;
        vi.stubEnv('HOME', workspace.root);
        vi.stubEnv('CFFIXED_USER_HOME', workspace.root);
        onTestFinished(() => vi.unstubAllEnvs());
        Workspace.prependPath(join(workspace.root, '.bin'), {
            yak: `set -e\nprintf '%s\\n' "$PWD" "$*" >> '${log}'\ntest "$HOME" = "$CFFIXED_USER_HOME"\ntest -d "$HOME/${support}"\npackage="$HOME/${support}/packages/Arch-Tools"\nmkdir -p "$package/0.1.0"\nprintf '0.1.0\\n' > "$package/manifest.txt"\nprintf '%s' '${manifest}' > "$package/0.1.0/manifest.yml"`,
        });
        workspace.write({
            'apps/Arches/Arches.csproj': CSPROJ('0.1.0'),
            [archive]: '',
            [`${packageRoot}0.1.0/old.rhp`]: 'obsolete',
            ...report({ 'apps/Arches/Arches.csproj': { publishable: true, versioned: true, targetExt: '.rhp', platforms: ['macOS'], evaluated: { configuration: 'Release', published: ['out/publish'], packed: 'out/package' } } }),
        });
        const bytes = await Stream.fromIterable([Zip.file('manifest.yml', new TextEncoder().encode(manifest))]).pipe(Stream.pipeThroughChannel(Zip.encode()), Stream.mkUint8Array, Effect.runPromise);
        writeFileSync(join(workspace.root, archive), bytes);
        const graph = await workspace.graph(plugin);

        await expect(workspace.execute(installYak, { graph, project: 'Arches', target: 'install' })).resolves.toStrictEqual({ success: true });
        expect(readFileSync(log, 'utf-8').trim().split('\n')).toStrictEqual([join(workspace.root, 'out/package'), 'install ./arch-tools-0.1.0-rh9_0-mac.yak']);

        expect([...workspace.files()].filter((path) => path.startsWith(packageRoot)).toSorted()).toStrictEqual([`${packageRoot}0.1.0/manifest.yml`, `${packageRoot}manifest.txt`]);

        host.platform = 'linux';

        await expect(workspace.execute(installYak, { graph, project: 'Arches', target: 'install' })).rejects.toThrow(/darwin or win32, not linux/u);
    });
});

describe('DotnetVersionActions for Yak', () => {
    test('reads published Yak distributions and max SemVer from the Yak HTTP API, returning null on 404 or missing file', async ({ workspace, report }) => {
        host.platform = 'darwin';
        const server = createServer((request, response) => {
            if (request.url === '/versions/Arches') {
                response.writeHead(200, { 'content-type': 'application/json' });
                response.end(
                    Formatter.formatJson([
                        { version: '0.1.0', distributions: [{ filename: 'arches-0.1.0-rh9_0-mac.yak' }] },
                        { version: '0.2.0-alpha.2', distributions: [{ filename: 'arches-0.2.0-alpha.2-rh9_0-mac.yak' }] },
                    ]),
                );
                return;
            }
            response.writeHead(404);
            response.end();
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
                'apps/Arches/Arches.csproj': CSPROJ('0.2.0-alpha.2'),
                'apps/Missing/Missing.csproj': CSPROJ('0.1.0'),
                ...report({ 'apps/Arches/Arches.csproj': { publishable: true, versioned: true, targetExt: '.rhp', platforms: ['macOS'] }, 'apps/Missing/Missing.csproj': { publishable: true, versioned: true, targetExt: '.rhp', platforms: ['macOS'] } }),
            })
            .graph(plugin, { yakSource: `${source}///` });
        const tree = new FsTree(workspace.root, false);
        const arches = await Workspace.versionActions(DotnetVersionActions, { tree, graph, project: 'Arches' });
        const missing = await Workspace.versionActions(DotnetVersionActions, { tree, graph, project: 'Missing' });
        const [latest, matchedFile, unmatchedFile, notFound] = await Promise.all([
            arches.readCurrentVersionFromRegistry(tree, {}),
            arches.readCurrentVersionFromRegistry(tree, { file: String.raw`out\ARCHES-0.1.0-RH9_0-MAC.YAK` }),
            arches.readCurrentVersionFromRegistry(tree, { file: 'out/arches-0.1.0-rh9_0-win.yak' }),
            missing.readCurrentVersionFromRegistry(tree, {}),
        ]);

        expect({
            latest: latest?.currentVersion,
            matchedFile: matchedFile?.currentVersion,
            unmatchedFile,
            notFound,
        }).toStrictEqual({
            latest: '0.2.0-alpha.2',
            matchedFile: '0.1.0',
            unmatchedFile: null,
            notFound: null,
        });
    });
});
