import plugin from '@rasm/nx-claude-code';
import { runCommands } from '@rasm/nx/executors/run/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

// --- [TESTS] ---------------------------------------------------------------------------

it('check fails for the plugin folder Claude Code refuses alone', async ({ workspace }) => {
    workspace.commands({ claude: `[ "$1 $2 $3" = 'plugin validate --strict' ] && grep -q description "$4/.claude-plugin/plugin.json"` });
    const graph = await workspace.write({ 'plugins/described/.claude-plugin/plugin.json': '{ "name": "described", "version": "1.0.0", "description": "Described" }', 'plugins/bare/.claude-plugin/plugin.json': '{ "name": "bare", "version": "1.0.0" }' }).graph(plugin);

    await expect(workspace.execute(runCommands, { graph, project: 'described', target: 'check--claude-code' })).resolves.toMatchObject({ success: true });
    await expect(workspace.execute(runCommands, { graph, project: 'bare', target: 'check--claude-code' })).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Exited', code: 1 } }] });
});

it('pack writes an archive named for the plugin into the folder of its project', async ({ workspace }) => {
    const graph = await workspace.write({ 'plugins/delegate/project.json': '{ "name": "delegate-plugin" }', 'plugins/delegate/.claude-plugin/plugin.json': '{ "name": "delegate", "version": "1.0.0" }' }).graph(plugin, { outputPath: '.artifacts/{projectName}' });

    expect(Workspace.outputs({ graph, project: 'delegate-plugin', target: 'pack' })).toStrictEqual(['.artifacts/delegate-plugin/delegate.zip']);
});
