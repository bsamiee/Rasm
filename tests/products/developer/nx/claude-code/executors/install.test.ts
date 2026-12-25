import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-claude-code';
import { installExecutor } from '@rasm/nx-claude-code/executors/install/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it
    .extend('log', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined))
    .extend('installer', ({ workspace }) => {
        workspace
            .install(import.meta.resolve('@rasm/nx-claude-code/package.json'))
            .write({ '.gitignore': '.bin\nnode_modules\nhome\n', 'plugins/delegate/.claude-plugin/plugin.json': '{ "name": "delegate", "version": "0.1.0" }', 'plugins/delegate/skills/review.md': '# review\n', 'home/delegate/removed.md': '# earlier\n', 'home/delegate/.in_use': 'session-1\n' });
        const installFolder = join(workspace.root, 'home/delegate');
        return {
            installFolder,
            received: () => readFileSync(join(workspace.root, 'home/arguments'), 'utf-8').trimEnd().split('\n'),
            installs: async (scope: string, rows: readonly object[], options: Parameters<typeof workspace.graph<{ readonly marketplace?: string }>>[1] = {}) => {
                workspace
                    .write({ 'home/installed.json': Formatter.formatJson({ pluginId: 'delegate@acme', scope }), 'home/list.json': Formatter.formatJson(rows) })
                    .commands({ claude: `case "$2" in install) printf '%s\\n' "$@" > home/arguments; echo 'Installing delegate'; cat home/installed.json ;; marketplace) echo '[]' ;; list) cat home/list.json ;; esac` });
                const graph = await workspace.graph(plugin, options);
                return workspace.execute(installExecutor, { graph, project: 'delegate', target: 'install' });
            },
        };
    });

// --- [TESTS] ---------------------------------------------------------------------------

test.for([
    {
        scope: 'user',
        rows: (root: string, installPath: string) => [
            { id: 'delegate@other', scope: 'user', installPath: root },
            { id: 'delegate@acme', scope: 'user', installPath },
        ],
    },
    {
        scope: 'project',
        rows: (root: string, installPath: string) => [
            { id: 'delegate@acme', scope: 'project', projectPath: join(root, 'elsewhere'), installPath: root },
            { id: 'delegate@acme', scope: 'project', projectPath: root, installPath },
        ],
    },
])('replaces the files Claude Code installed in $scope scope with the workspace ones, keeping its record of running sessions', async ({ scope, rows }, { workspace, installer, log }) => {
    await installer.installs(scope, rows(workspace.root, installer.installFolder));

    const installed = [...workspace.files()].filter((file) => file.startsWith('home/delegate/')).toSorted();

    expect(installed).toStrictEqual(['.claude-plugin/plugin.json', '.in_use', 'skills/review.md'].map((file) => join('home/delegate', file)));
    expect(['.in_use', 'skills/review.md'].map((file) => readFileSync(join(installer.installFolder, file), 'utf-8'))).toStrictEqual(['session-1\n', '# review\n']);
    expect(log.mock.calls).toStrictEqual([[`installed: plugins/delegate as delegate@acme in ${installer.installFolder}`]]);
});

test.for([
    { marketplace: 'the default marketplace', files: { '.claude-plugin/marketplace.json': '{ "name": "acme", "plugins": [] }' }, options: {}, selected: (root: string) => ['--marketplace', join(root, '.claude-plugin/marketplace.json')] },
    { marketplace: 'a configured marketplace', files: { 'catalog/plugins.json': '{ "name": "acme", "plugins": [] }' }, options: { marketplace: 'catalog/plugins.json' }, selected: (root: string) => ['--marketplace', join(root, 'catalog/plugins.json')] },
    { marketplace: 'no marketplace for a workspace holding none', files: {}, options: {}, selected: () => [] },
])('names $marketplace to Claude Code', async ({ files, options, selected }, { workspace, installer }) => {
    workspace.write(files);

    await installer.installs('user', [{ id: 'delegate@acme', scope: 'user', installPath: installer.installFolder }], options);

    expect(installer.received()).toStrictEqual(['plugin', 'install', 'delegate', ...selected(workspace.root), '--json']);
});

test.for([
    { row: 'it loads in place from a folder', rows: [{ id: 'delegate@acme', scope: 'user', readFromFolder: '/work/delegate' }], refusal: 'delegate@acme: refused (Claude Code loads this plugin in place from /work/delegate)' },
    { row: 'it lists nowhere', rows: [], refusal: 'delegate@acme: missing (installPath)' },
])('refuses a plugin Claude Code reports $row', async ({ rows, refusal }, { installer }) => {
    await expect(installer.installs('user', rows)).rejects.toThrow(refusal);
});
