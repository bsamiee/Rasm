import { realpathSync } from 'node:fs';
import { join, matchesGlob, relative, resolve, sep } from 'node:path';
import { installSwift } from '@rasm/nx-swift/executors/install';
import { runSwift } from '@rasm/nx-swift/executors/run';
import { upgradeSwift } from '@rasm/nx-swift/executors/upgrade';
import { Workspace } from '@rasm/testing/workspace';
import { Array, Option, Predicate, Record } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { collectEnabledTaskSyncGeneratorsFromTaskGraph } from 'nx/src/utils/sync-generators';
import { describe, expect } from 'vitest';
import { compiledBy, invoked, it, MODULES, readPlatforms, settings, SHARED } from '#/fixtures';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('SwiftPM packages as swift package describe reports them', () => {
    it('reads a package with a remote dependency and no resolved file without resolving or fetching it', ({ fixture: { graph, fetched } }) => {
        expect({ inferred: 'Remote' in graph.nodes, fetched }).toStrictEqual({ inferred: true, fetched: [] });
    });

    it('infers one project per package, the scheme building it naming and holding it, and one per module other than a test, held by a product or not, at the module folder', ({ fixture: { graph } }) => {
        expect(Record.collect(graph.nodes, (name, { data: { root } }) => `${name}@${root}`).toSorted()).toStrictEqual([
            'Consumer@packages/consumer',
            'Core@libs/Core',
            'Fixture-Package@Fixture.xcworkspace',
            'Kit@packages/kit/Sources/Kit',
            'KitPackage@packages/kit',
            'Loose@libs/Loose',
            'Middle@libs/Middle',
            'Probe@apps/Viewer/Probe',
            'Quoted@x; touch pwned/Sources/Quoted',
            'Remote@packages/remote',
            'Shell@x; touch pwned',
            'Signer@packages/signer',
            'Tool@apps/Tool',
            'Viewer@apps/Viewer',
        ]);
    });

    it('records a local package dependency as static on its manifest and each module dependency SwiftPM reports as implicit', ({ fixture: { graph } }) => {
        expect({ Consumer: new Set(graph.dependencies['Consumer']), Middle: graph.dependencies['Middle'], Tool: graph.dependencies['Tool'] }).toStrictEqual({
            Consumer: new Set([
                { source: 'Consumer', target: 'KitPackage', type: 'static' },
                { source: 'Consumer', target: 'Kit', type: 'implicit' },
            ]),
            Middle: [{ source: 'Middle', target: 'Core', type: 'implicit' }],
            Tool: [{ source: 'Tool', target: 'Middle', type: 'implicit' }],
        });
    });

    it('hashes every source file SwiftPM compiles for a package and each local package it depends on, and no source of another package', ({ fixture: { graph, workspace } }) => {
        const compiled = ['packages/consumer', 'packages/kit'].flatMap((folder) => compiledBy(workspace, folder));
        const inputs = (graph.nodes['Consumer']?.data.targets?.['build']?.inputs ?? []).filter(Predicate.isString).map((input) => input.replace(/^\{workspaceRoot\}\//u, ''));
        const covered = (file: string) => inputs.some((input) => matchesGlob(file, input));

        expect({ compiled: compiled.length, uncovered: compiled.filter((file) => !covered(file)), foreign: ['apps/Tool/main.swift', 'packages/signer/Sources/Signer/main.swift'].filter(covered) }).toStrictEqual({ compiled: 2, uncovered: [], foreign: [] });
    });

    it('signs and versions an executable product named apart from its module by the entitlements and Info.plist that module holds', async ({ fixture: { graph } }) => {
        const { products = [] } = await Workspace.targetOptions(installSwift.options, { graph, project: 'Signer', target: 'install' });
        const signer = graph.nodes['Signer']?.data;

        expect({
            product: products[0]?.product,
            entitled: products[0]?.sign.includes('packages/signer/Sources/Signer/Signer.entitlements'),
            packHashesPlist: signer?.targets?.['pack']?.inputs?.includes('{workspaceRoot}/packages/signer/Sources/Signer/Info.plist'),
            version: signer?.release?.version?.versionActionsOptions,
            tags: signer?.tags,
        }).toStrictEqual({
            product: 'signer-cli',
            entitled: true,
            packHashesPlist: true,
            version: { manifest: 'Sources/Signer/Info.plist' },
            tags: ['release'],
        });
    });
});

describe('Xcode projects and their shared schemes', () => {
    it('gives the folder of a Swift package and an Xcode project one project merging the targets of both under zero fabricated tags', async ({ fixture: { graph } }) => {
        const viewer = Option.getOrThrow(Record.get(graph.nodes, 'Viewer'));
        const { runs } = await Workspace.targetOptions(runSwift.options, { graph, project: 'Viewer', target: 'build' });

        expect({
            technologies: viewer.data.metadata?.technologies?.toSorted(),
            platforms: readPlatforms(viewer.data.metadata),
            tags: viewer.data.tags,
            tools: runs.map(([tool]) => tool),
            hasCheck: 'check' in (viewer.data.targets ?? {}),
        }).toStrictEqual({
            technologies: ['swift', 'xcode'],
            platforms: ['darwin'],
            tags: ['release'],
            tools: ['swift', 'xcodebuild'],
            hasCheck: true,
        });
    });

    it('runs xcodebuild analyze in check with zero hk invocation even when .config/hk.pkl exists', async ({ fixture: { graph } }) => {
        const [viewerCheck, packageCheck] = await Promise.all([Workspace.targetOptions(runSwift.options, { graph, project: 'Viewer', target: 'check' }), Workspace.targetOptions(runSwift.options, { graph, project: 'Fixture-Package', target: 'check' })]);

        expect({
            viewer: viewerCheck.runs.map(([tool, action]) => `${tool} ${action}`),
            package: packageCheck.runs,
        }).toStrictEqual({
            viewer: ['xcodebuild analyze'],
            package: invoked('analyze'),
        });
    });

    it('hashes each Info.plist and entitlements file xcodebuild resolves for the target in every configuration', ({ fixture: { root, graph, workspace } }) => {
        const located = ['Debug', 'Release']
            .flatMap((configuration) => settings(workspace, ['-project', 'apps/Viewer/Viewer.xcodeproj', '-configuration', configuration]))
            .flatMap(({ buildSettings: { SRCROOT, INFOPLIST_FILE, CODE_SIGN_ENTITLEMENTS } }) => [resolve(SRCROOT, INFOPLIST_FILE), resolve(SRCROOT, CODE_SIGN_ENTITLEMENTS)])
            .map((at) => join('{workspaceRoot}', relative(root, realpathSync(at))));
        const hashed = graph.nodes['Viewer']?.data.targets?.['build']?.inputs?.filter(Predicate.isString) ?? [];

        expect({ resolved: Array.dedupe(located).length, unhashed: Array.difference(located, hashed) }).toStrictEqual({ resolved: 3, unhashed: [] });
    });

    it('hashes the file XCODE_XCCONFIG_FILE names into every xcodebuild target, which applies it to each target it builds', ({ fixture: { graph } }) => {
        const targets = [
            ['Viewer', 'build'],
            ['Viewer', 'install'],
            ['Fixture-Package', 'build'],
            ['Fixture-Package', 'test'],
        ] as const;

        expect(targets.map(([project, target]) => graph.nodes[project]?.data.targets?.[target]?.inputs?.includes(`{workspaceRoot}/${SHARED}`))).toStrictEqual([true, true, true, true]);
    });

    it('runs each target that calls xcodebuild into the shared build folder alone, and leaves SwiftPM targets free to run beside others', ({ fixture: { graph } }) => {
        const targets = [
            ['Viewer', 'build'],
            ['Viewer', 'install'],
            ['Viewer', 'pack'],
            ['Viewer', 'clean'],
            ['Fixture-Package', 'build'],
            ['Fixture-Package', 'test'],
            ['Fixture-Package', 'clean'],
            ['Signer', 'build'],
            ['Signer', 'pack'],
        ] as const;

        expect(targets.map(([project, target]) => graph.nodes[project]?.data.targets?.[target]?.parallelism)).toStrictEqual([false, false, false, false, false, false, false, true, true]);
    });

    it('hashes the folder of each package target the products it links reach, and no other target or test target of that package', ({ fixture: { graph } }) => {
        const hashed = graph.nodes['Viewer']?.data.targets?.['build']?.inputs?.filter(Predicate.isString) ?? [];

        expect(['libs/Middle', 'libs/Core', 'libs/Loose', 'apps/Tool', 'libs/tests/CoreTests'].filter((folder) => hashed.includes(join('{workspaceRoot}', folder, '**/*')))).toStrictEqual(['libs/Middle', 'libs/Core']);
    });

    it('archives the application its install command installs at /Applications/Viewer.app below its DSTROOT, as xcodebuild resolves that command', async ({ fixture: { graph, workspace } }) => {
        const { runs = [] } = await Workspace.targetOptions(installSwift.options, { graph, project: 'Viewer', target: 'install' });
        const [tool, ...archive] = runs[0] ?? [];

        expect({ invocations: runs.length, tool, landed: settings(workspace, archive).map(({ buildSettings }) => join(sep, relative(buildSettings.DSTROOT, buildSettings.TARGET_BUILD_DIR), buildSettings.WRAPPER_NAME)) }).toStrictEqual({ invocations: 1, tool: 'xcodebuild', landed: ['/Applications/Viewer.app'] });
    });

    it('releases an application whose Info.plist states no SUFeedURL through attach alone, with no Sparkle feed to publish', ({ fixture: { graph } }) => {
        expect(Array.intersection(['attach', 'nx-release-publish'], Record.keys(graph.nodes['Viewer']?.data.targets ?? {}))).toStrictEqual(['attach']);
    });

    it('attaches pack outputs cleanly without keeping the .xcarchive beside them', ({ fixture: { graph } }) => {
        const tasks = Workspace.taskGraph({ graph, projects: ['Viewer'], targets: ['attach'], configuration: 'release' });
        const packReleaseOutputs = Workspace.outputs({ graph, project: 'Viewer', target: 'pack', configuration: 'release' });
        const buildReleaseOutputs = Workspace.outputs({ graph, project: 'Viewer', target: 'build', configuration: 'release' });

        expect({
            tasks: Record.keys(tasks.tasks).toSorted(),
            packReleaseOutputs,
            buildReleaseOutputs,
        }).toStrictEqual({
            tasks: ['Viewer:attach:release', 'Viewer:build:release', 'Viewer:pack:release'],
            packReleaseOutputs: ['dist/packages/Viewer/*.dmg'],
            buildReleaseOutputs: ['apps/Viewer/.build/out/Products/Release/Probe', 'dist/archives/Viewer/Viewer.xcarchive'],
        });
    });
});

describe('a package a workspace scheme lists', () => {
    it('builds and tests the package through its workspace scheme in place of swift build and swift test, hashing the Package.resolved the workspace one links to', async ({ fixture: { graph } }) => {
        const targets = ['build', 'check', 'test'] as const;
        const [build, test] = await Promise.all([Workspace.targetOptions(runSwift.options, { graph, project: 'Fixture-Package', target: 'build' }), Workspace.targetOptions(runSwift.options, { graph, project: 'Fixture-Package', target: 'test' })]);

        expect({
            compiled: Array.intersection([...targets], Record.keys(graph.nodes['Fixture-Package']?.data.targets ?? {})),
            runs: [build.runs, test.runs],
            locked: targets.map((target) => graph.nodes['Fixture-Package']?.data.targets?.[target]?.inputs?.includes('{workspaceRoot}/Package.resolved')),
        }).toStrictEqual({ compiled: targets, runs: [invoked('build'), invoked('test')], locked: [true, true, true] });
    });

    it('runs the sync generator writing the scheme from SwiftPM before the build and test of the scheme, and before no task of an application scheme', ({ fixture: { root, graph } }) => {
        const synced = (project: string, target: string) => [...collectEnabledTaskSyncGeneratorsFromTaskGraph(Workspace.taskGraph({ graph, projects: [project], targets: [target] }), graph, readNxJson(root))];

        expect({ build: synced('Fixture-Package', 'build'), test: synced('Fixture-Package', 'test'), application: synced('Viewer', 'build') }).toStrictEqual({
            build: ['@rasm/nx-swift:package-schemes'],
            test: ['@rasm/nx-swift:package-schemes'],
            application: [],
        });
    });

    it('selects the build, check, and test of the scheme by the folder of every module an edit touches, a module no test target reaches included', ({ fixture: { graph } }) => {
        const folders = MODULES.map((module) => `{workspaceRoot}/${graph.nodes[module]?.data.root}/**/*`);

        expect(Record.fromIterableWith(['build', 'check', 'test'], (target) => [target, Array.intersection(folders, (graph.nodes['Fixture-Package']?.data.targets?.[target]?.inputs ?? []).filter(Predicate.isString))])).toStrictEqual({
            build: ['{workspaceRoot}/libs/Core/**/*', '{workspaceRoot}/libs/Loose/**/*', '{workspaceRoot}/libs/Middle/**/*', '{workspaceRoot}/apps/Tool/**/*'],
            check: ['{workspaceRoot}/libs/Core/**/*', '{workspaceRoot}/libs/Loose/**/*', '{workspaceRoot}/libs/Middle/**/*', '{workspaceRoot}/apps/Tool/**/*'],
            test: ['{workspaceRoot}/libs/Core/**/*', '{workspaceRoot}/libs/Loose/**/*', '{workspaceRoot}/libs/Middle/**/*', '{workspaceRoot}/apps/Tool/**/*'],
        });
    });

    it('gives an executable module its install, pack, attach, and clean targets, and a library module no target', ({ fixture: { graph } }) => {
        expect({ Tool: Record.keys(graph.nodes['Tool']?.data.targets ?? {}).toSorted(), Core: Record.keys(graph.nodes['Core']?.data.targets ?? {}) }).toStrictEqual({
            Tool: ['attach', 'clean', 'install', 'pack'],
            Core: [],
        });
        expect(graph.nodes['Tool']?.data.targets?.['clean']?.executor).toBe('@rasm/nx:clean');
    });

    it('places the package in one project named after the scheme building it at the workspace folder with zero fabricated tags and merged upgrade and clean', ({ fixture: { graph } }) => {
        const scheme = graph.nodes['Fixture-Package']?.data;

        expect({
            root: scheme?.root,
            tags: scheme?.tags,
            metadata: { technologies: scheme?.metadata?.technologies?.toSorted(), platforms: readPlatforms(scheme?.metadata) },
            owned: Array.intersection(['upgrade', 'clean'], Record.keys(scheme?.targets ?? {})).toSorted(),
            edges: (graph.dependencies['Fixture-Package'] ?? []).toSorted((left, right) => left.target.localeCompare(right.target)),
            manifest: (['build', 'check', 'test'] as const).map((target) => Array.intersection(['{workspaceRoot}/Package.swift', '{workspaceRoot}/Package.resolved'], (scheme?.targets?.[target]?.inputs ?? []).filter(Predicate.isString))),
            rooted: Record.keys(Record.filter(graph.nodes, ({ data: { root } }) => root === '.')),
        }).toStrictEqual({
            root: 'Fixture.xcworkspace',
            tags: [],
            metadata: { technologies: ['swift', 'xcode'], platforms: ['darwin'] },
            owned: ['clean', 'upgrade'],
            edges: MODULES.map((target) => ({ source: 'Fixture-Package', target, type: 'implicit' })),
            manifest: Array.makeBy(3, () => ['{workspaceRoot}/Package.swift', '{workspaceRoot}/Package.resolved']),
            rooted: [],
        });
    });

    it('merges SwiftPM and Xcode upgrade on Fixture-Package without self-dependence and depends Viewer upgrade on Fixture-Package', async ({ fixture: { graph } }) => {
        const upgrades = Record.collect(graph.nodes, (name, { data }) => ({ name, dependsOn: data.targets?.['upgrade']?.dependsOn ?? [] })).filter(({ dependsOn }) => dependsOn.length > 0);
        const packageOptions = await Workspace.targetOptions(upgradeSwift.options, { graph, project: 'Fixture-Package', target: 'upgrade' });

        expect({
            dependencies: Record.fromIterableWith(upgrades, ({ name, dependsOn }) => [name, dependsOn]),
            packages: packageOptions.packages,
            requirements: packageOptions.requirements,
            seeds: packageOptions.containers?.map(({ seed }) => seed),
        }).toStrictEqual({
            dependencies: {
                Viewer: [{ projects: ['Fixture-Package'], target: 'upgrade', params: 'forward' }],
            },
            packages: ['.'],
            requirements: [],
            seeds: ['Package.resolved'],
        });
    });
});

describe('the graph as a whole', () => {
    it('states every root, input, output, and working folder workspace-relative and posix, naming no folder of this machine', ({ fixture: { graph, root } }) => {
        expect({ unportable: Workspace.unportable(graph), machine: JSON.stringify(graph).includes(root) }).toStrictEqual({ unportable: [], machine: false });
    });
});
