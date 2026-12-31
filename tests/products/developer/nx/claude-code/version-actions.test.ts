import { join, posix } from 'node:path';
import { FsTree } from '@nx/devkit/internal';
import plugin from '@rasm/nx-claude-code';
import ClaudeCodeVersionActions from '@rasm/nx-claude-code/version-actions';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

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

const test = Workspace.it.extend('versioned', ({ workspace }) => async (marketplaceText?: string) => {
    const root = 'plugins/delegate';
    const file = posix.join(root, '.claude-plugin', 'plugin.json');
    const project = '@acme/delegate';
    const options = { marketplace: 'catalog/marketplace.json' };
    workspace.write({ [file]: manifest('1.0.0'), [posix.join(root, 'package.json')]: Formatter.formatJson({ name: project, private: true }), ...(marketplaceText !== undefined && { [options.marketplace]: marketplaceText }) });
    workspace.committed()('remote', 'add', 'origin', 'https://github.com/acme/tools.git');
    vi.stubEnv('GIT_DIR', join(workspace.root, '.git'));
    const graph = await workspace.graph(plugin, options);
    const tree = new FsTree(workspace.root, false);
    const actions = await Workspace.versionActions(ClaudeCodeVersionActions, { tree, graph, project });
    return { tree, file, catalog: options.marketplace, update: (version: string) => actions.updateProjectVersion(tree, version) };
});

// --- [TESTS] ---------------------------------------------------------------------------

test('moves the manifest and the release archive its marketplace row downloads, dropping the checksum and version of the former archive', async ({ versioned }) => {
    const { tree, file, catalog, update } = await versioned(marketplace({ source: 'archive', url: 'https://github.com/former/tools/releases/download/%40acme/delegate%401.0.0/delegate.zip', sha256: 'deadbeef' }, { version: '1.0.0' }));

    await update('1.1.0');

    expect([file, catalog].map((path) => tree.read(path, 'utf-8'))).toStrictEqual([manifest('1.1.0'), marketplace({ source: 'archive', url: 'https://github.com/acme/tools/releases/download/%40acme/delegate%401.1.0/delegate.zip' })]);
});

test.for([{ listing: 'its folder in the marketplace', marketplaceText: marketplace({ source: 'directory', path: './plugins/delegate' }) }, { listing: 'no marketplace' }])('moves the manifest alone for a plugin with $listing', async ({ marketplaceText }, { versioned }) => {
    const { tree, file, update } = await versioned(marketplaceText);

    await update('1.1.0');

    expect(tree.listChanges().map(({ path, content }) => [path, content?.toString()])).toStrictEqual([[file, manifest('1.1.0')]]);
});

test.for([
    { input: 'a prerelease, which Claude Code plugins do not take', version: '1.1.0-beta.0', refusal: /plugin\.json: mismatch .*1\.1\.0-beta\.0/v },
    { input: 'a marketplace cut short', version: '1.1.0', marketplaceText: '{ "name": "acme"', refusal: /^catalog\/marketplace\.json: undecodable/v },
])('refuses $input without writing any file', async ({ version, marketplaceText, refusal }, { versioned }) => {
    const { tree, update } = await versioned(marketplaceText);

    await expect(update(version)).rejects.toThrow(refusal);
    expect(tree.listChanges()).toStrictEqual([]);
});
