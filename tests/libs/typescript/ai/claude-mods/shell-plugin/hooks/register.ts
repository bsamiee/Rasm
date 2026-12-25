import { Mod } from '@rasm/claude-mods/mod';
import { registerMod } from '@rasm/claude-mods/register';
import { Bash } from '@rasm/claude-mods/session/bash';
import { DetachedProcesses } from '@rasm/claude-mods/session/detached-processes';
import { Engine } from '@rasm/claude-mods/session/engine';
import { ToolCalls } from '@rasm/claude-mods/session/tool-calls';
import type { On, PluginOptions } from 'claude-code';
import { Layer } from 'effect';
import { runOperation } from '#/sample-plugin/hooks/run-operation';
import { operations } from '#/shell-plugin/hooks/operations';

// --- [COMPOSITION] ---------------------------------------------------------------------

const perform = runOperation<Bash | DetachedProcesses | ToolCalls>({ ...operations, Bash, DetachedProcesses, Engine });
const programs = Layer.succeed(Bash.Programs, [{ name: 'paint', flags: '--out=', values: { '--out': { roles: ['write'] } } }]);
const mod = new Mod({ layer: Layer.mergeAll(Layer.provide(Bash.layer, programs), DetachedProcesses.layer, ToolCalls.layer), commands: { evaluate: { description: 'Runs one operation', run: (e) => perform(e.args) } } });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const register = (on: On, options: PluginOptions) => {
    registerMod(on, options, mod);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
