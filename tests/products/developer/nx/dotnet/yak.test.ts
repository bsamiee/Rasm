import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { FsTree, flushChanges } from '@nx/devkit/internal';
import plugin from '@rasm/nx-dotnet';
import { installYak } from '@rasm/nx-dotnet/executors/yak-install';
import { packYak } from '@rasm/nx-dotnet/executors/yak-pack';
import DotnetVersionActions from '@rasm/nx-dotnet/version-actions';
import { refused } from '@rasm/testing/errors';
import { listen } from '@rasm/testing/server';
import { Workspace } from '@rasm/testing/workspace';
import { Effect, Option, Record, Schema } from 'effect';
import { Yaml } from 'effect/encoding';
import { describe, expect, vi } from 'vitest';
import { test } from '#/analyzer';

vi.mock(import('node:process'), async (actual) => ({
    ...(await actual()),
    get platform() {
        return host.platform;
    },
}));

// --- [CONSTANTS] -----------------------------------------------------------------------

const host = vi.hoisted((): { platform: NodeJS.Platform } => ({ platform: 'darwin' }));
const DERIVED_MANIFEST = 'name: arches\nversion: $version\nauthors:\n    - Suite\ndescription: Rhino arches plug-in\n';
const LITERAL_MANIFEST = (version: string) => `# Marks points\nname: marker\nversion: ${version} # bumped by nx release\nauthors:\n    - Suite\ndescription: Marks points\n`;
const CSPROJ = (version?: string) => `<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net9.0</TargetFramework>\n${version === undefined ? '' : `    <Version>${version}</Version>\n`}  </PropertyGroup>\n</Project>\n`;

// --- [MODELS] --------------------------------------------------------------------------

const Workflow = Schema.Struct({ jobs: Schema.Record(Schema.String, Schema.Struct({ steps: Schema.Array(Schema.Struct({ run: Schema.optionalKey(Schema.String), env: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) })) })) });
const PublishOptions = Schema.Struct({ commands: Schema.Array(Schema.String), credentials: Schema.Array(Schema.String) });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Yak target inference', () => {
    test.for([
        { platforms: ['macOS'], expected: 'mac', metadataPlatforms: ['darwin'] },
        { platforms: ['Windows'], expected: 'win', metadataPlatforms: ['win32'] },
        { platforms: ['macOS', 'Windows', 'Linux'], expected: 'any', metadataPlatforms: undefined },
    ])('derives Yak --platform ($expected) and metadata.platforms from MSBuild SupportedPlatform ($platforms)', async ({ platforms, expected, metadataPlatforms }, { workspace, report }) => {
        host.platform = 'darwin';
        const graph = await workspace
            .write({
                'apps/Arches/Arches.csproj': CSPROJ('0.1.0'),
                'apps/Arches/manifest.yml': DERIVED_MANIFEST,
                ...report({
                    'apps/Arches/Arches.csproj': {
                        publishable: true,
                        versioned: true,
                        platforms,
                        evaluated: { configuration: 'Release', outputs: ['out/bin'], published: ['out/publish'], packed: 'out/package' },
                    },
                }),
            })
            .graph(plugin);
        const target = graph.nodes['Arches']?.data.targets;
        const packOptions = Option.getOrUndefined(Schema.decodeUnknownOption(packYak.options)(target?.['pack']?.options));
        const installOptions = Option.getOrUndefined(Schema.decodeUnknownOption(installYak.options)(target?.['install']?.options));
        const publishOptions = Option.getOrUndefined(Schema.decodeUnknownOption(PublishOptions)(target?.['nx-release-publish']?.options));
        const declaredPlatforms: unknown = graph.nodes['Arches']?.data.metadata?.['platforms'];

        expect({
            technologies: graph.nodes['Arches']?.data.metadata?.technologies,
            platforms: declaredPlatforms,
            tags: graph.nodes['Arches']?.data.tags,
            packPlatform: packOptions?.platform,
            packTech: target?.['pack']?.metadata?.technologies,
            installName: installOptions?.name,
            publish: publishOptions,
            publishTech: target?.['nx-release-publish']?.metadata?.technologies,
            hasAttach: 'attach' in (target ?? {}),
        }).toStrictEqual({
            technologies: ['dotnet', 'C#', 'yak'],
            platforms: metadataPlatforms,
            tags: ['release'],
            packPlatform: expected,
            packTech: ['yak'],
            installName: 'arches',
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
                'apps/Arches/manifest.yml': DERIVED_MANIFEST,
                ...report({
                    'apps/Arches/Arches.csproj': {
                        publishable: true,
                        versioned: true,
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
        const pack = Option.getOrUndefined(Schema.decodeUnknownOption(packYak.options)(targets['bundle']?.options));
        const publish = Option.getOrUndefined(Schema.decodeUnknownOption(PublishOptions)(targets['nx-release-publish']?.options));

        expect({
            pack,
            installDeps: targets['deploy-local']?.dependsOn,
            publish,
            versionOptions: graph.nodes['Arches']?.data.release?.version?.versionActionsOptions,
        }).toStrictEqual({
            pack: { source: 'out/publish', outputPath: '.artifacts/yak/Arches', platform: 'mac', outputs: ['.artifacts/yak/Arches/*.yak'] },
            installDeps: ['bundle'],
            publish: { commands: ['YAK_TOKEN="$RHINO_PACKAGE_TOKEN" yak push {args.file} --source https://yak.example.test'], credentials: ['RHINO_PACKAGE_TOKEN'] },
            versionOptions: { manifests: ['Arches.csproj'], releases: [], yak: { name: 'arches', source: 'https://yak.example.test' } },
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
                'apps/Arches/manifest.yml': DERIVED_MANIFEST,
                ...report({ 'apps/Arches/Arches.csproj': { publishable: true, versioned: true, platforms: ['macOS'] } }),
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
                'apps/Arches/manifest.yml': DERIVED_MANIFEST,
                'out/publish/manifest.yml': DERIVED_MANIFEST,
                'out/publish/Arches.rhp': 'plugin binary',
                'out/publish/old-0.0.1-mac.yak': 'ignored stale archive in publish dir',
                'out/package/arches-0.0.9-rh9_0-mac.yak': 'earlier archive',
                'out/package/notes.txt': 'kept sibling',
                ...report({ 'apps/Arches/Arches.csproj': { publishable: true, versioned: true, platforms: ['macOS'], evaluated: { configuration: 'Release', published: ['out/publish'], packed: 'out/package' } } }),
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
            remaining: ['out/package/arches-0.1.0-rh9_0-mac.yak', 'out/package/notes.txt'],
        });
    });

    test('replaces an earlier archive when source and outputPath are the same folder and omits --platform for any', async ({ workspace, report }) => {
        host.platform = 'darwin';
        const log = join(workspace.root, 'yak.log');
        Workspace.prependPath(join(workspace.root, '.bin'), {
            yak: `printf '%s\\n' "$@" > '${log}'\ncontents=$(find . -type f | sort)\nprintf '%s\\n' "$contents" > marker-1.2.3-any-any.yak`,
        });
        const graph = await workspace
            .write({
                'rhino/Marker.csproj': CSPROJ(),
                'rhino/manifest.yml': LITERAL_MANIFEST('1.2.3'),
                'rhino/marker-1.2.2-any-any.yak': 'earlier archive',
                ...report({ 'rhino/Marker.csproj': { evaluated: { configuration: 'Release', outputs: ['rhino'], packed: 'rhino' } } }),
            })
            .graph(plugin);

        await expect(workspace.execute(packYak, { graph, project: 'Marker', target: 'pack' })).resolves.toStrictEqual({ success: true });

        expect({
            args: readFileSync(log, 'utf-8').trim().split('\n'),
            staged: readFileSync(join(workspace.root, 'rhino/marker-1.2.3-any-any.yak'), 'utf-8').trim().split('\n').toSorted(),
            archives: [...workspace.files()].filter((file) => file.endsWith('.yak')),
        }).toStrictEqual({
            args: ['build'],
            staged: ['./Marker.csproj', './manifest.yml'],
            archives: ['rhino/marker-1.2.3-any-any.yak'],
        });
    });

    test('uninstalls before installing built .yak archives on darwin and refuses linux', async ({ workspace, report }) => {
        host.platform = 'darwin';
        const log = join(workspace.root, 'install.log');
        Workspace.prependPath(join(workspace.root, '.bin'), { yak: `printf '%s\\n' "$*" >> '${log}'` });
        const graph = await workspace
            .write({
                'apps/Arches/Arches.csproj': CSPROJ('0.1.0'),
                'apps/Arches/manifest.yml': DERIVED_MANIFEST,
                'out/package/arches-0.1.0-rh9_0-mac.yak': 'archive bytes',
                ...report({ 'apps/Arches/Arches.csproj': { publishable: true, versioned: true, platforms: ['macOS'], evaluated: { configuration: 'Release', published: ['out/publish'], packed: 'out/package' } } }),
            })
            .graph(plugin);

        await expect(workspace.execute(installYak, { graph, project: 'Arches', target: 'install' })).resolves.toStrictEqual({ success: true });
        expect(readFileSync(log, 'utf-8').trim().split('\n')).toStrictEqual(['uninstall arches', `install ${join(workspace.root, 'out/package/arches-0.1.0-rh9_0-mac.yak')}`]);

        host.platform = 'linux';

        await expect(workspace.execute(installYak, { graph, project: 'Arches', target: 'install' })).rejects.toThrow(/darwin or win32, not linux/u);
    });
});

describe('DotnetVersionActions for Yak', () => {
    test('updates .csproj while leaving derived manifest.yml ($version) untouched', async ({ workspace, report }) => {
        host.platform = 'darwin';
        const graph = await workspace
            .write({
                'apps/Arches/Arches.csproj': CSPROJ('0.1.0'),
                'apps/Arches/manifest.yml': DERIVED_MANIFEST,
                ...report({ 'apps/Arches/Arches.csproj': { publishable: true, versioned: true, platforms: ['macOS'] } }),
            })
            .graph(plugin);
        const tree = new FsTree(workspace.root, false);
        const actions = await Workspace.versionActions(DotnetVersionActions, { tree, graph, project: 'Arches' });

        await expect(actions.readCurrentVersionFromSourceManifest(tree)).resolves.toStrictEqual({ currentVersion: '0.1.0', manifestPath: 'apps/Arches/Arches.csproj' });

        await actions.updateProjectVersion(tree, '0.2.0');
        flushChanges(workspace.root, tree.listChanges());

        expect(readFileSync(join(workspace.root, 'apps/Arches/Arches.csproj'), 'utf-8')).toContain('<Version>0.2.0</Version>');
        expect(readFileSync(join(workspace.root, 'apps/Arches/manifest.yml'), 'utf-8')).toBe(DERIVED_MANIFEST);
    });

    test('rewrites literal manifest.yml version preserving comments and refuses duplicate shadowing keys', async ({ workspace, report }) => {
        host.platform = 'darwin';
        const graph = await workspace
            .write({
                'rhino/Marker.csproj': CSPROJ(),
                'rhino/manifest.yml': LITERAL_MANIFEST('1.0.0'),
                ...report({ 'rhino/Marker.csproj': { platforms: ['macOS'] } }),
            })
            .graph(plugin);
        const tree = new FsTree(workspace.root, false);
        const actions = await Workspace.versionActions(DotnetVersionActions, { tree, graph, project: 'Marker' });

        await expect(actions.readCurrentVersionFromSourceManifest(tree)).resolves.toStrictEqual({ currentVersion: '1.0.0', manifestPath: 'rhino/manifest.yml' });

        await actions.updateProjectVersion(tree, '2.3.4');
        flushChanges(workspace.root, tree.listChanges());

        expect(readFileSync(join(workspace.root, 'rhino/manifest.yml'), 'utf-8')).toBe(LITERAL_MANIFEST('2.3.4'));
        await expect(actions.readCurrentVersionFromSourceManifest(tree)).resolves.toStrictEqual({ currentVersion: '2.3.4', manifestPath: 'rhino/manifest.yml' });

        const shadowed = 'name: marker\nversion: 1.0.0\nversion: 5.5.5\nauthors:\n    - Suite\ndescription: Shadowed\n';
        tree.write('rhino/manifest.yml', shadowed);

        await expect(actions.updateProjectVersion(tree, '2.3.5')).rejects.toThrow(/rhino\/manifest\.yml/u);
        expect(tree.read('rhino/manifest.yml', 'utf-8')).toBe(shadowed);
    });

    test('reads published Yak distributions and max SemVer from the Yak HTTP API, returning null on 404 or missing file', async ({ workspace, report }) => {
        host.platform = 'darwin';
        const { port } = await listen(0, (request, response) => {
            if (request.url === '/versions/arches') {
                response.writeHead(200, { 'content-type': 'application/json' });
                response.end(
                    Schema.encodeSync(Schema.fromJsonString(Schema.Unknown))([
                        { version: '0.1.0', distributions: [{ filename: 'arches-0.1.0-rh9_0-mac.yak' }] },
                        { version: '0.2.0-alpha.2', distributions: [{ filename: 'arches-0.2.0-alpha.2-rh9_0-mac.yak' }] },
                    ]),
                );
                return;
            }
            response.writeHead(404);
            response.end();
        });
        const source = `http://127.0.0.1:${port}`;
        const graph = await workspace
            .write({
                'apps/Arches/Arches.csproj': CSPROJ('0.2.0-alpha.2'),
                'apps/Arches/manifest.yml': DERIVED_MANIFEST,
                'apps/Missing/Missing.csproj': CSPROJ('0.1.0'),
                'apps/Missing/manifest.yml': DERIVED_MANIFEST.replace('name: arches', 'name: missing'),
                ...report({ 'apps/Arches/Arches.csproj': { publishable: true, versioned: true, platforms: ['macOS'] }, 'apps/Missing/Missing.csproj': { publishable: true, versioned: true, platforms: ['macOS'] } }),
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
