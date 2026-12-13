import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { delimiter, dirname, join } from 'node:path';
import { env, execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { workspaceRoot } from '@nx/devkit';
import { Workspace } from '@rasm/testing/nx/workspace';
import { vitestConfig } from '@rasm/testing/vitest';
import { Schema } from 'effect';
import { nxProjectGraph } from 'nx/src/project-graph/nx-deps-cache';
import { beforeAll, expect } from 'vitest';
import { TraceEvent } from '#/trace-event';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const TRACER = import.meta.resolve('#/trace');
const NX = fileURLToPath(import.meta.resolve('nx/bin/nx'));
const OWNERS = {
    GRAPH_PLUGINS: [join(workspaceRoot, 'products/developer/nx'), dirname(fileURLToPath(import.meta.resolve('@rasm/nx/package.json')))].join(delimiter),
    GRAPH_NX: dirname(fileURLToPath(import.meta.resolve('nx/package.json'))),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const graph = (options: NodeJS.ProcessEnv = {}) =>
    execFileSync(
        ...Workspace.spawned(execPath, [NX, 'show', 'projects', '--json'], {
            cwd: workspaceRoot,
            env: { ...env, NX_DAEMON: 'false', ...options },
            stdio: ['ignore', 'pipe', 'pipe'],
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

beforeAll(() => {
    graph();
}, vitestConfig.long.hookTimeout);

it('starts no process or thread, reads or writes no files, and imports no heavy runtime from plugin code once warm', ({ scratch }) => {
    const trace = join(scratch('nx-graph-'), 'trace.jsonl');
    graph({ ...OWNERS, NODE_OPTIONS: `--import=${TRACER}`, GRAPH_TRACE: trace });
    const events = Schema.decodeSync(Schema.Array(TraceEvent))(readFileSync(trace, 'utf-8').split('\n').filter(Boolean));

    expect([events.some(({ what }) => what.startsWith(nxProjectGraph)), events.filter(({ owned }) => owned)]).toStrictEqual([true, []]);
});
