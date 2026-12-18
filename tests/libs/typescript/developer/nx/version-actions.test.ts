import { join } from 'node:path';
import { execPath } from 'node:process';
import { DependencyType } from '@nx/devkit';
import { FsTree } from '@nx/devkit/internal';
import { versionActions } from '@rasm/nx/version-actions';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Effect, MutableRef, Schema, SchemaTransformation } from 'effect';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(versionActions.updateLocks, () => {
    it('updates matching lockfiles and returns only those whose content changed, honoring dryRun and skipLockFileUpdate', async ({ workspace }) => {
        workspace.write({ 'nx.json': '{}', 'a/tool.lock': 'v1', 'b/tool.lock': 'v2', 'tools/bump.mjs': "import { readFileSync, writeFileSync } from 'node:fs';\n\nif (readFileSync('tool.lock', 'utf-8') === 'v1') { writeFileSync('tool.lock', 'v2'); }\n" });
        const hook = versionActions.updateLocks('tool.lock', [execPath, join(workspace.root, 'tools/bump.mjs')]);

        const dry = await hook(workspace.root, { dryRun: true });
        const skipped = await hook(workspace.root, { dryRun: false, rootVersionActionsOptions: { skipLockFileUpdate: true } });
        const applied = await hook(workspace.root, { dryRun: false });

        expect(dry).toStrictEqual({ changedFiles: [], deletedFiles: [] });
        expect(skipped).toStrictEqual({ changedFiles: [], deletedFiles: [] });
        expect(applied).toStrictEqual({ changedFiles: ['a/tool.lock'], deletedFiles: [] });
    });
});

describe(versionActions, () => {
    const Manifest = Schema.fromJsonString(Schema.Struct({ version: Schema.NonEmptyString }));
    const Options = Schema.Struct({ file: Schema.optionalKey(Schema.NonEmptyString) });

    const CustomActions = versionActions({ options: Options, manifests: (_actions, { file = 'manifest.json' }) => [file], decode: ({ text }) => Schema.decodeEffect(Manifest)(text) })({
        readVersion: ({ manifest }) => Effect.succeed(manifest.version),
        writeVersion: ({ text, file }, next) => versionActions.requireStableSemver(next, file).pipe(Effect.map((stable) => text.replace(/"version":\s*"[^"]+"/v, `"version": "${stable}"`))),
    });

    it('reads and updates source manifests with typed options, stable semver validation, and safe defaults', async ({ workspace }) => {
        workspace.write({ 'pkg/custom.json': '{\n  "version": "1.0.0"\n}\n' });
        const tree = new FsTree(workspace.root, false);
        const graph = { nodes: { pkg: { name: 'pkg', type: 'lib' as const, data: { root: 'pkg', release: { version: { versionActionsOptions: { file: 'custom.json' } } } } } }, dependencies: {} };
        const actions = await Workspace.versionActions(CustomActions, { tree, graph, project: 'pkg' });

        const source = await actions.readCurrentVersionFromSourceManifest(tree);
        const logs = await actions.updateProjectVersion(tree, '1.2.0');
        const noOp = await actions.updateProjectVersion(tree, '1.2.0');
        const defaults = await Promise.all([actions.readCurrentVersionFromRegistry(tree, {}), actions.readDependencies(tree, graph), actions.readCurrentVersionOfDependency(tree, graph, 'other'), actions.updateProjectDependencies(tree, graph, {})]);

        expect({ exclude: actions.excludeManifestsFromFormatting, manifests: actions.validManifestFilenames, source, logs, noOp, written: tree.read('pkg/custom.json', 'utf-8') }).toStrictEqual({
            exclude: true,
            manifests: ['custom.json'],
            source: { currentVersion: '1.0.0', manifestPath: 'pkg/custom.json' },
            logs: ['Updated pkg/custom.json'],
            noOp: [],
            written: '{\n  "version": "1.2.0"\n}\n',
        });
        expect(defaults).toStrictEqual([null, [], { currentVersion: null, dependencyCollection: null }, []]);
        await expect(actions.updateProjectVersion(tree, '1.2.1-beta.1')).rejects.toThrow(/major\.minor\.patch/v);
    });

    it('resolves preserved dependency collections', () => {
        expect([false, ['dependencies'] as const, true].map((setting) => [...versionActions.preservedDependencyCollections(setting)])).toStrictEqual([[], ['dependencies'], ['dependencies', 'devDependencies', 'peerDependencies', 'optionalDependencies']]);
    });

    it('resolves existing multi-candidate manifests without init and refuses readVersion when no manifest is configured', async ({ workspace }) => {
        workspace.write({ 'pkg/second.json': '{ "version": "2.0.0" }\n' });
        const tree = new FsTree(workspace.root, false);
        const graph = { nodes: { pkg: { name: 'pkg', type: 'lib' as const, data: { root: 'pkg' } } }, dependencies: {} };
        const MultiActions = versionActions({ options: Schema.Struct({}), manifests: ['first.json', 'second.json'], decode: ({ text }) => Schema.decodeEffect(Manifest)(text) })({ readVersion: ({ manifest }) => Effect.succeed(manifest.version) });
        const EmptyActions = versionActions({ options: Schema.Struct({}), manifests: null, decode: ({ text }) => Schema.decodeEffect(Manifest)(text) })({ readVersion: ({ manifest }) => Effect.succeed(manifest.version) });
        const empty = await Workspace.versionActions(EmptyActions, { tree, graph, project: 'pkg' });
        const multi = new MultiActions(empty.releaseGroup, graph.nodes.pkg, empty.finalConfigForProject);

        await expect(multi.readCurrentVersionFromSourceManifest(tree)).resolves.toStrictEqual({ currentVersion: '2.0.0', manifestPath: 'pkg/second.json' });
        await expect(empty.readCurrentVersionFromSourceManifest(tree)).rejects.toThrow(/No manifest configured for pkg/v);
    });

    it('delegates omitted readDependencies to super, supports writeVersion without readVersion, and decodes versionActionsOptions once per instance', async ({ workspace }) => {
        workspace.write({ 'pkg/manifest.json': '{ "version": "1.0.0" }\n', 'dep/manifest.json': '{ "version": "1.0.0" }\n' });
        const tree = new FsTree(workspace.root, false);
        const graph = {
            nodes: { pkg: { name: 'pkg', type: 'lib' as const, data: { root: 'pkg', release: { version: { versionActionsOptions: { file: 'manifest.json' } } } } }, dep: { name: 'dep', type: 'lib' as const, data: { root: 'dep' } } },
            dependencies: { pkg: [{ source: 'pkg', target: 'dep', type: DependencyType.static }], dep: [] },
        };
        const decodes = MutableRef.make(0);
        const CountedFile = Schema.NonEmptyString.pipe(
            Schema.decodeTo(
                Schema.NonEmptyString,
                SchemaTransformation.transform({
                    decode: (value) => {
                        MutableRef.incrementAndGet(decodes);
                        return value;
                    },
                    encode: (value) => value,
                }),
            ),
        );
        const WriteOnlyActions = versionActions({ options: Schema.Struct({ file: Schema.optionalKey(CountedFile) }), manifests: (_actions, { file = 'manifest.json' }) => [file], decode: ({ text }) => Schema.decodeEffect(Manifest)(text) })({
            writeVersion: ({ text }, next) => Effect.succeed(text.replace(/"version":\s*"[^"]+"/v, `"version": "${next}"`)),
        });
        const actions = await Workspace.versionActions(WriteOnlyActions, { tree, graph, project: 'pkg' });

        const dependencies = await actions.readDependencies(tree, graph);
        const logs = await actions.updateProjectVersion(tree, '2.0.0');
        const source = await actions.readCurrentVersionFromSourceManifest(tree);

        expect({ dependencies, logs, source, written: tree.read('pkg/manifest.json', 'utf-8'), decodes: MutableRef.get(decodes) }).toStrictEqual({
            dependencies: [{ source: 'pkg', target: 'dep', type: DependencyType.static }],
            logs: ['Updated pkg/manifest.json'],
            source: null,
            written: '{ "version": "2.0.0" }\n',
            decodes: 1,
        });
    });
});
