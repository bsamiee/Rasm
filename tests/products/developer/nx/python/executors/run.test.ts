import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

const program = `import { readFileSync } from 'node:fs';
import { runExecutor } from ${Formatter.formatJson(import.meta.resolve('@rasm/nx-python/executors/run/executor'))};
const { taskGraph, options, context } = JSON.parse(readFileSync('call.json', 'utf-8'));
const [{ reason }] = await Promise.allSettled([Array.fromAsync(runExecutor(taskGraph, options, {}, context))]);
console.log(reason?.message);
`;

// --- [TESTS] ---------------------------------------------------------------------------

it('ends the check a cancelled batch runs and starts none of those waiting for its slot', async ({ workspace }) => {
    const names = ['first', 'second'];
    const options = Record.fromIterableWith(names, (name) => [`${name}:check`, { project: '.', selection: [], command: ['checker', name] }]);
    const manifests = Record.fromIterableWith(names, (name) => [`${name}/project.json`, Formatter.formatJson({ name, targets: { check: { executor: '@rasm/nx-python:run', options: options[`${name}:check`] } } })]);
    const graph = await workspace.write(manifests).graph({});
    const [context, secondContext] = names.map((project) => workspace.context({ graph, project, target: 'check' }));
    const taskGraph = { ...context?.taskGraph, tasks: { ...context?.taskGraph?.tasks, ...secondContext?.taskGraph?.tasks } };
    workspace.write({ 'call.json': Formatter.formatJson({ taskGraph, options, context }) }).commands({ uv: 'echo started >> checks.txt\nkill -TERM "$PPID"\nsleep 20\necho finished >> checks.txt' });

    const { stdout } = spawnSync(...workspace.spawned(execPath, ['--input-type=module', '--eval', program], { encoding: 'utf-8', env: { NX_PARALLEL: '1' } }));

    expect([stdout, readFileSync(join(workspace.root, 'checks.txt'), 'utf-8')]).toStrictEqual(['task cancelled by SIGTERM\n', 'started\n']);
});
