import { Policy } from '@rasm/agent-policy/policy';
import { enforce } from '@rasm/claude-code/enforcement';
import { host } from '@rasm/claude-code/mod';
import type { On } from 'claude-code';
import { ghidra } from '#/rules/ghidra';
import { programs } from '#/rules/programs';
import { removal } from '#/rules/removal';
import { search } from '#/rules/search';
import { tasks } from '#/rules/tasks';
import { waits } from '#/rules/waits';

// --- [COMPOSITION] ---------------------------------------------------------------------

function register(on: On) {
    host(on, enforce(new Policy(programs, search, removal, waits, tasks, ghidra)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
