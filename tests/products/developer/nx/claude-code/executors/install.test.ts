import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-claude-code';
import { install } from '@rasm/nx-claude-code/executors/install/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-claude-code:install', () => {
    it('passes --marketplace directly to claude plugin install and preserves .in_use while replacing files', async ({ workspace }) => {
        vi.spyOn(console, 'log').mockReturnValue(undefined);
        const log = join(workspace.root, 'claude.log');
        const installDir = join(workspace.root, 'installed-delegate');
        mkdirSync(installDir, { recursive: true });
        writeFileSync(join(installDir, 'stale.txt'), 'old');
        writeFileSync(join(installDir, '.in_use'), 'session-1\n');
        Workspace.prependPath(join(workspace.root, '.bin'), {
            claude: [`printf '%s\\n' "$*" >> "${log}"`, 'case "$2" in', `  install) printf '%s\\n' '${Formatter.formatJson({ pluginId: 'delegate@rasm', scope: 'user' })}' ;;`, `  list) printf '%s\\n' '${Formatter.formatJson([{ id: 'delegate@rasm', scope: 'user', installPath: installDir }])}' ;;`, 'esac'].join('\n'),
        });
        const graph = await workspace
            .install(import.meta.resolve('@rasm/nx-claude-code/package.json'))
            .write({
                '.gitignore': '.bin\nnode_modules\ninstalled-delegate\n*.log\n',
                '.claude-plugin/marketplace.json': '{ "name": "rasm", "plugins": [] }',
                'plugins/claude/delegate/package.json': '{ "name": "@rasm/delegate", "private": true }',
                'plugins/claude/delegate/.claude-plugin/plugin.json': '{ "name": "delegate", "version": "0.1.0" }',
                'plugins/claude/delegate/skills/demo.md': '# demo\n',
            })
            .graph(plugin);

        await workspace.execute(install, { graph, project: '@rasm/delegate', target: 'install' });

        expect(readFileSync(log, 'utf-8').trim().split('\n')).toStrictEqual([`plugin install delegate --marketplace ${workspace.root} --json`, 'plugin list --json']);
        expect([existsSync(join(installDir, 'stale.txt')), readFileSync(join(installDir, '.in_use'), 'utf-8'), readFileSync(join(installDir, 'skills/demo.md'), 'utf-8')]).toStrictEqual([false, 'session-1\n', '# demo\n']);
    });
});
