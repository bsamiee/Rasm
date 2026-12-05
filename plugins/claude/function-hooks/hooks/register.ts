import { Policy } from '@rasm/agent-policy/policy';
import { enforce } from '@rasm/claude-code/enforcement';
import { mount } from '@rasm/claude-code/mount';
import type { On } from 'claude-code';
import { ghidra } from '#/rules/ghidra';
import { programs } from '#/rules/programs';
import { search } from '#/rules/search';
import { tasks } from '#/rules/tasks';
import { waits } from '#/rules/waits';

// --- [COMPOSITION] ---------------------------------------------------------------------

function register(on: On) {
    mount(on, enforce(new Policy(programs, search, waits, tasks, ghidra)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
