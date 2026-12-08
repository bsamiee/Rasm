import { effect } from '@effect/vitest';
import type { ProjectGraph } from '@nx/devkit';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import plugin from '@rasm/nx-claude-code';
import ClaudeCodeVersionActions from '@rasm/nx-claude-code/version-actions';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Effect, type Record, Schema } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { FsTree } from 'nx/src/generators/tree';
import { assert, describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST_FILE = 'plugins/claude/delegate/.claude-plugin/plugin.json';
const GRAPH: ProjectGraph = { nodes: { delegate: { name: 'delegate', type: 'app', data: { root: 'plugins/claude/delegate' } } }, dependencies: {} };

const manifestText = (version: string) => `{\n    "name": "delegate",\n    "version": "${version}",\n    "description": "Delegate"\n}\n`;

// --- [MODELS] --------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown, { space: 4 });

// --- [OPERATIONS] ----------------------------------------------------------------------

const openVersionActions = Effect.fnUntraced(function* (workspace: Workspace, files: Record.ReadonlyRecord<string, string>, project: string) {
    const graph = yield* Effect.promise(() =>
        workspace
            .write({
                'nx.json': '{ "release": { "projects": ["tag:release"], "projectsRelationship": "independent" } }',
                ...files,
            })
            .graph(plugin),
    );
    const tree = new FsTree(workspace.root, false);
    const actions = yield* Effect.promise(() => Workspace.versionActions(ClaudeCodeVersionActions, { tree, graph, project, release: readNxJson(workspace.root).release }));
    return { actions, tree };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-claude-code version actions', () => {
    effect.prop(
        'rewrites plugin.json version cleanly and reads it back',
        { parts: Schema.Tuple([Schema.Natural, Schema.Natural, Schema.Natural]) },
        Effect.fnUntraced(function* ({ parts }) {
            const version = parts.join('.');
            const tree = createTreeWithEmptyWorkspace();
            tree.write(MANIFEST_FILE, manifestText('1.0.0'));
            const actions = yield* Effect.promise(() => Workspace.versionActions(ClaudeCodeVersionActions, { tree, graph: GRAPH, project: 'delegate' }));

            yield* Effect.promise(() => actions.updateProjectVersion(tree, version));

            assert.deepStrictEqual([tree.read(MANIFEST_FILE, 'utf-8'), yield* Effect.promise(() => actions.readCurrentVersionFromSourceManifest(tree))], [manifestText(version), { currentVersion: version, manifestPath: MANIFEST_FILE }]);
        }),
    );

    it('updates marketplace archive url using ReleaseVersion and GitHub remote slug, dropping sha256 and version', async ({ workspace }) => {
        const marketplace = `{
    "name": "rasm",
    "plugins": [
        {
            "name": "code",
            "source": "./plugins/shared/code"
        },
        {
            "name": "delegate",
            "version": "0.1.0",
            "source": {
                "source": "archive",
                "url": "https://github.com/acme/repo/releases/download/%40rasm/delegate%400.1.0/delegate.zip",
                "sha256": "deadbeef"
            },
            "description": "Delegate"
        }
    ]
}
`;
        workspace.write({
            'nx.json': '{ "release": { "projects": ["tag:release"], "projectsRelationship": "independent" } }',
            'plugins/claude/delegate/package.json': '{ "name": "@rasm/delegate", "private": true }',
            [MANIFEST_FILE]: manifestText('0.1.0'),
            '.claude-plugin/marketplace.json': marketplace,
        });
        const git = workspace.committed();
        git('remote', 'add', 'origin', 'https://github.com/bsamiee/Rasm.git');
        const graph = await workspace.graph(plugin);
        const tree = new FsTree(workspace.root, false);
        const actions = await Workspace.versionActions(ClaudeCodeVersionActions, { tree, graph, project: '@rasm/delegate', release: readNxJson(workspace.root).release });

        const logs = await actions.updateProjectVersion(tree, '0.2.0');
        const updated = tree.read('.claude-plugin/marketplace.json', 'utf-8') ?? '';

        expect(logs).toStrictEqual([`wrote: ${MANIFEST_FILE}`, 'wrote: .claude-plugin/marketplace.json']);
        expect(updated).toBe(`{
    "name": "rasm",
    "plugins": [
        {
            "name": "code",
            "source": "./plugins/shared/code"
        },
        {
            "name": "delegate",
            "source": {
                "source": "archive",
                "url": "https://github.com/bsamiee/Rasm/releases/download/%40rasm/delegate%400.2.0/delegate.zip"
            },
            "description": "Delegate"
        }
    ]
}
`);
        await expect(actions.readCurrentVersionFromRegistry(tree, {})).resolves.toBeNull();
    });

    it('refuses prerelease versions and shadowed duplicate keys without writing', async ({ workspace }) => {
        const { actions, tree } = await Effect.runPromise(openVersionActions(workspace, { [MANIFEST_FILE]: manifestText('1.0.0') }, 'delegate'));

        await expect(actions.updateProjectVersion(tree, '1.1.0-beta.0')).rejects.toThrow(`${MANIFEST_FILE} takes a major.minor.patch version alone, not 1.1.0-beta.0`);
        expect(tree.read(MANIFEST_FILE, 'utf-8')).toBe(manifestText('1.0.0'));

        const shadowed = '{ "name": "delegate", "version": "1.0.0", "version": "5.5.5" }';
        tree.write(MANIFEST_FILE, shadowed);

        await expect(actions.updateProjectVersion(tree, '1.1.0')).rejects.toThrow(`${MANIFEST_FILE} states version 5.5.5 once 1.1.0 is written`);
        expect(tree.read(MANIFEST_FILE, 'utf-8')).toBe(shadowed);
    });

    it('honors custom marketplace path via versionActionsOptions', async ({ workspace }) => {
        workspace.write({
            'nx.json': '{ "release": { "projects": ["tag:release"], "projectsRelationship": "independent" } }',
            'plugins/claude/delegate/package.json': '{ "name": "@rasm/delegate", "private": true }',
            [MANIFEST_FILE]: manifestText('0.1.0'),
            'custom/marketplace.json': Schema.encodeSync(Json)({ name: 'custom', plugins: [{ name: 'delegate', source: { source: 'archive', url: 'https://github.com/acme/repo/releases/download/old/delegate.zip' } }] }),
        });
        const git = workspace.committed();
        git('remote', 'add', 'origin', 'https://github.com/bsamiee/Rasm.git');
        const graph = await workspace.graph(plugin, { marketplace: 'custom/marketplace.json' });
        const tree = new FsTree(workspace.root, false);
        const actions = await Workspace.versionActions(ClaudeCodeVersionActions, { tree, graph, project: '@rasm/delegate', release: readNxJson(workspace.root).release });

        const logs = await actions.updateProjectVersion(tree, '0.3.0');

        expect(logs).toStrictEqual([`wrote: ${MANIFEST_FILE}`, 'wrote: custom/marketplace.json']);
        expect(Schema.decodeSync(Json)(tree.read('custom/marketplace.json', 'utf-8') ?? '{}')).toStrictEqual({
            name: 'custom',
            plugins: [{ name: 'delegate', source: { source: 'archive', url: 'https://github.com/bsamiee/Rasm/releases/download/%40rasm/delegate%400.3.0/delegate.zip' } }],
        });
    });

    it('does not partially write plugin.json when marketplace.json fails to decode', async ({ workspace }) => {
        const { actions, tree } = await Effect.runPromise(openVersionActions(workspace, { [MANIFEST_FILE]: manifestText('1.0.0'), '.claude-plugin/marketplace.json': '{ invalid' }, 'delegate'));

        await expect(actions.updateProjectVersion(tree, '1.1.0')).rejects.toThrow('.claude-plugin/marketplace.json does not decode');
        expect(tree.read(MANIFEST_FILE, 'utf-8')).toBe(manifestText('1.0.0'));
    });
});
