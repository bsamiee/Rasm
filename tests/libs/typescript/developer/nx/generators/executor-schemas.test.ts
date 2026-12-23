import { readJson } from '@nx/devkit';
import { FsTree, flushChanges } from '@nx/devkit/internal';
import { generate } from '@rasm/nx/generators/executor-schemas/generator';
import { Workspace } from '@rasm/testing-nx/workspace';
import { combineOptionsForExecutor } from 'nx/src/devkit-internals';
import { describe, expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it.extend('tree', ({ workspace }) => {
    workspace.write({
        'package.json': '{ "name": "repo", "private": true, "workspaces": ["packages/*"] }',
        'nx.json': '{}',
        'packages/plugin/package.json': '{ "name": "plugin", "type": "module", "executors": "./executors.json" }',
        'packages/plugin/executors.json': '{ "executors": { "run": { "implementation": "./executor.js#execute", "schema": "./schema.json", "description": "Stale" } } }',
        'packages/plugin/executor.js':
            "import { Schema } from 'effect';\n\nconst Run = Schema.Struct({ cwd: Schema.String.annotate({ description: 'Folder the command runs in', default: '.' }) }).annotate({ description: 'Runs the command in its folder' });\nconst execute = Object.assign(() => Promise.resolve({ success: true }), { options: Run });\nexport { execute };\n",
        'packages/other/package.json': '{ "name": "other" }',
    });
    workspace.install(import.meta.resolve('effect/package.json'));
    return new FsTree(workspace.root, false);
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('executor-schemas sync generator', () => {
    test('generates the options and executor description, reports changed files, and is idempotent', async ({ workspace, tree }) => {
        const { outOfSyncDetails } = await generate(tree);
        const schema = readJson<Parameters<typeof combineOptionsForExecutor>[3]>(tree, 'packages/plugin/schema.json');
        const { executors } = readJson<{ readonly executors: Readonly<Record<string, { readonly description: string }>> }>(tree, 'packages/plugin/executors.json');
        flushChanges(workspace.root, tree.listChanges());
        const synced = new FsTree(workspace.root, false);
        await generate(synced);

        expect(outOfSyncDetails.toSorted()).toStrictEqual(['packages/plugin/executors.json', 'packages/plugin/schema.json']);
        expect(executors['run']?.description).toBe('Runs the command in its folder');
        expect(combineOptionsForExecutor({}, '', { options: {} }, schema, 'plugin', null)).toStrictEqual({ cwd: '.', __unparsed__: [] });
        expect(combineOptionsForExecutor({ cwd: 'nested/build' }, '', { options: {} }, schema, 'plugin', null)).toStrictEqual({ cwd: 'nested/build', __unparsed__: [] });
        expect(() => {
            combineOptionsForExecutor({ cwd: 3 }, '', { options: {} }, schema, 'plugin', null);
        }).toThrow(/cwd/v);
        expect(synced.listChanges()).toStrictEqual([]);
    });

    test('refuses a row whose implementation exports no options schema, naming the row', async ({ workspace, tree }) => {
        workspace.write({ 'packages/plugin/executor.js': 'const execute = () => Promise.resolve({ success: true });\nexport { execute };\n' });

        await expect(generate(tree)).rejects.toThrow(/^packages\/plugin\/executors\.json run: /v);
    });
});
