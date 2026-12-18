import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { basename, delimiter, dirname, join } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { workspaceRoot } from '@nx/devkit';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Schema } from 'effect';
import { nxProjectGraph } from 'nx/src/project-graph/nx-deps-cache';
import { expect } from 'vitest';
import { TraceEvent } from '#/trace-event';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const TRACER = import.meta.resolve('#/trace');
const CHECKOUT = workspaceRoot;
const NX = fileURLToPath(import.meta.resolve('nx/bin/nx'));
const OWNERS = { GRAPH_PLUGINS: [join(CHECKOUT, 'products/developer/nx'), dirname(fileURLToPath(import.meta.resolve('@rasm/nx/package.json')))].join(delimiter), GRAPH_NX: dirname(fileURLToPath(import.meta.resolve('nx/package.json'))) };

// --- [OPERATIONS] ----------------------------------------------------------------------

const graph = (workspace: Workspace, options: NodeJS.ProcessEnv = {}) => execFileSync(...workspace.spawned(execPath, [NX, 'show', 'projects', '--json'], { cwd: CHECKOUT, env: options, stdio: ['ignore', 'pipe', 'pipe'] }));

// --- [COMPOSITION] ---------------------------------------------------------------------

it('starts no process or thread, reads or writes no files, and imports no heavy runtime from plugin code once warm', ({ scratch, workspace }) => {
    graph(workspace);
    const trace = join(scratch('nx-graph-'), 'trace.jsonl');
    graph(workspace, { ...OWNERS, NODE_OPTIONS: `--import=${TRACER}`, GRAPH_TRACE: trace });
    const events = Schema.decodeSync(Schema.Array(TraceEvent))(readFileSync(trace, 'utf-8').split('\n').filter(Boolean));
    const graphPath = join(workspace.environment().NX_WORKSPACE_DATA_DIRECTORY, basename(nxProjectGraph));

    expect([events.some(({ what }) => what.startsWith(graphPath)), events.filter(({ owned }) => owned)]).toStrictEqual([true, []]);
});
