import { FsTree } from '@nx/devkit/internal';
import plugin from '@rasm/nx-claude-code';
import ClaudeCodeVersionActions from '@rasm/nx-claude-code/version-actions';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'plugins/delegate/.claude-plugin/plugin.json';
const MARKETPLACE = 'catalog/marketplace.json';

// --- [OPERATIONS] ----------------------------------------------------------------------

const manifest = (version: string) => `{\n    "name": "delegate",\n    "version": "${version}",\n    "description": "Delegate"\n}\n`;
const marketplace = (source: object, row: object = {}) =>
    Formatter.formatJson(
        {
            name: 'acme',
            plugins: [
                { name: 'code', source: './plugins/code' },
                { name: 'delegate', ...row, source, description: 'Delegate' },
            ],
        },
        { space: 4 },
    );

const test = Workspace.it.extend('versioned', ({ workspace }) => async (files: Parameters<typeof workspace.write>[0]) => {
    workspace.write({ [MANIFEST]: manifest('1.0.0'), 'plugins/delegate/package.json': '{ "name": "@acme/delegate", "private": true }', ...files });
    workspace.committed()('remote', 'add', 'origin', 'https://github.com/acme/tools.git');
    const graph = await workspace.graph(plugin, { marketplace: MARKETPLACE });
    const tree = new FsTree(workspace.root, false);
    const actions = await Workspace.versionActions(ClaudeCodeVersionActions, { tree, graph, project: '@acme/delegate' });
    return { tree, update: (version: string) => actions.updateProjectVersion(tree, version) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

test('moves the manifest and the release archive its marketplace row downloads, dropping the checksum and version of the former archive', async ({ versioned }) => {
    const { tree, update } = await versioned({ [MARKETPLACE]: marketplace({ source: 'archive', url: 'https://github.com/former/tools/releases/download/%40acme/delegate%401.0.0/delegate.zip', sha256: 'deadbeef' }, { version: '1.0.0' }) });

    await update('1.1.0');

    expect([MANIFEST, MARKETPLACE].map((file) => tree.read(file, 'utf-8'))).toStrictEqual([manifest('1.1.0'), marketplace({ source: 'archive', url: 'https://github.com/acme/tools/releases/download/%40acme/delegate%401.1.0/delegate.zip' })]);
});

test.for([
    { listing: 'its folder in the marketplace', files: { [MARKETPLACE]: marketplace({ source: 'directory', path: './plugins/delegate' }) } },
    { listing: 'no marketplace', files: {} },
])('moves the manifest alone for a plugin with $listing', async ({ files }, { versioned }) => {
    const { tree, update } = await versioned(files);

    await update('1.1.0');

    expect(tree.listChanges().map(({ path, content }) => [path, content?.toString()])).toStrictEqual([[MANIFEST, manifest('1.1.0')]]);
});

test.for([
    { input: 'a prerelease, which Claude Code plugins do not take', version: '1.1.0-beta.0', files: {}, refusal: /plugin\.json: mismatch .*1\.1\.0-beta\.0/v },
    { input: 'a marketplace cut short', version: '1.1.0', files: { [MARKETPLACE]: '{ "name": "acme"' }, refusal: /^catalog\/marketplace\.json: undecodable/v },
])('refuses $input without writing any file', async ({ version, files, refusal }, { versioned }) => {
    const { tree, update } = await versioned(files);

    await expect(update(version)).rejects.toThrow(refusal);
    expect(tree.listChanges()).toStrictEqual([]);
});
