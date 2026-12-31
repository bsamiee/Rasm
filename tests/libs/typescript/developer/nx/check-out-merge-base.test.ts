import { existsSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { delimiter, dirname, join } from 'node:path';
import { checkOutMergeBase } from '@rasm/nx/check-out-merge-base';
import { NxRuntime } from '@rasm/nx/runtime';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Effect } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const it = Workspace.it.extend('history', async ({ workspace }) => {
    const graph = await workspace
        .write({ '.gitignore': '.bin/\n.cache/\nbuilt.txt\nlocal.txt\n', 'package.json': '{ "name": "repo", "workspaces": ["lib"] }', 'package-lock.json': '{}', 'lib/package.json': '{ "name": "lib", "nx": { "targets": { "bench": { "executor": "nx:noop" } } } }', 'input.txt': 'fork' })
        .graph({});

    const task = { graph, project: 'lib', target: 'bench' };
    const git = workspace.nested(task).committed();
    const fork = git('rev-parse', 'HEAD').toString().trim();

    const commit = (input: string) => {
        workspace.write({ 'input.txt': input });
        git('commit', '--quiet', '--all', '--message', input);
        return git('rev-parse', 'HEAD').toString().trim();
    };

    git('switch', '--quiet', '--create', 'upstream');
    commit('upstream');
    git('switch', '--quiet', 'main');
    commit('head');
    return {
        fork,
        commit,
        read: (tree: string, file: string) => (existsSync(join(tree, file)) ? readFileSync(join(tree, file), 'utf-8') : undefined),
        checkOut: <A>(base: string, use: (tree: string, sides: Effect.Success<ReturnType<typeof checkOutMergeBase>>) => A) =>
            NxRuntime(
                checkOutMergeBase(workspace.context(task), { base }).pipe(
                    Effect.map((sides) => use(sides.base.root, sides)),
                    Effect.scoped,
                ),
            ),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('checkOutMergeBase', () => {
    it('checks out the merge base of HEAD and the ref, its variables below the workspace pointing into it, beside the workspace as it is', async ({ workspace, history: { fork, read, checkOut } }) => {
        const observed = await checkOut('upstream', (tree, { base, head }) => ({ sha: base.sha, inputs: [base, head].map(({ root }) => read(root, 'input.txt')), cache: base.environment['CACHE_DIR'] === join(tree, '.cache'), head }));

        expect(observed).toStrictEqual({ sha: fork, inputs: ['fork', 'head'], cache: true, head: { root: workspace.root, environment: {} } });
    });

    it('maps each path below one checkout to its place in another, those that already stand there and those of the machine as they are', ({ workspace }) => {
        const { root } = workspace;
        const tree = join(root, '.cache', 'merge-base');
        vi.stubEnv('PATH', [join(root, 'node_modules', '.bin'), join(tree, 'tools'), dirname(root), `${root}-beside`].join(delimiter));

        expect([tree, root].map((checkout) => checkOutMergeBase.environmentIn({ root, tree: checkout })['PATH'])).toStrictEqual([[join(tree, 'node_modules', '.bin'), join(tree, 'tools'), dirname(root), `${root}-beside`].join(delimiter), undefined]);
    });

    it('moves the one tree of the repository between merge bases, keeping what a run built, dropping what it left untracked, and reading the root files Git ignores from the workspace', async ({ workspace, history: { commit, read, checkOut } }) => {
        const first = await checkOut('upstream', (tree) => {
            writeFileSync(join(tree, 'built.txt'), 'built');
            writeFileSync(join(tree, 'stray.txt'), 'stray');
            return tree;
        });

        workspace.write({ 'local.txt': 'local' });
        const next = commit('next');

        const second = await checkOut('main', (tree, { base }) => ({ tree, sha: base.sha, files: ['input.txt', 'built.txt', 'stray.txt', 'local.txt'].map((file) => read(tree, file)) }));

        expect(second).toStrictEqual({ tree: first, sha: next, files: ['next', 'built', undefined, 'local'] });
    });

    it.for([
        { state: 'holds no repository', broken: (tree: string) => rmSync(join(tree, '.git')) },
        { state: 'lost files', broken: (tree: string) => rmSync(join(tree, 'input.txt')) },
        { state: 'is gone', broken: (tree: string) => renameSync(tree, `${tree}-gone`) },
    ])('checks the merge base out again where its tree $state, leaving the edits of the workspace', async ({ broken }, { workspace, history: { read, checkOut } }) => {
        broken(await checkOut('upstream', (tree) => tree));
        workspace.write({ 'input.txt': 'edited' });

        await expect(checkOut('upstream', (tree) => [read(tree, 'input.txt'), read(workspace.root, 'input.txt')])).resolves.toStrictEqual(['fork', 'edited']);
    });
});
