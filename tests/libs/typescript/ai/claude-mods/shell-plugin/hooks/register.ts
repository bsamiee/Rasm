import { runHook } from '@rasm/claude-mods/hooks/run';
import { superviseProcesses } from '@rasm/claude-mods/hooks/supervise-processes';
import { Mod } from '@rasm/claude-mods/mod';
import { registerMod } from '@rasm/claude-mods/register';
import { DetachedProcesses } from '@rasm/claude-mods/session/detached-processes';
import { ToolCalls } from '@rasm/claude-mods/session/tool-calls';
import type { On, PluginOptions } from 'claude-code';
import { Layer } from 'effect';
import { evaluate } from '#/sample-plugin/hooks/evaluate';
import { operations } from '#/shell-plugin/hooks/operations';

// --- [COMPOSITION] ---------------------------------------------------------------------

const perform = evaluate<DetachedProcesses | ToolCalls>(operations);
const mod = new Mod({ layer: Layer.merge(DetachedProcesses.layer, ToolCalls.layer), commands: { evaluate: { description: 'Runs one operation' } } });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

function register(on: On, options: PluginOptions) {
    registerMod(on, options, mod);
    superviseProcesses(on, mod);
    on('command.run', { command: 'evaluate' }, ($, e, next) => runHook($, mod, next, () => perform(e.args)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
