import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { basename, delimiter, dirname, join } from 'node:path';
import process, { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { workspaceRoot } from '@nx/devkit';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Schema } from 'effect';
import { nxFileMap } from 'nx/src/project-graph/nx-deps-cache';
import { expect } from 'vitest';
import { TraceEvent } from '#/trace-event';

// --- [OPERATIONS] ----------------------------------------------------------------------

const projects = Schema.decodeSync(Schema.fromJsonString(Schema.NonEmptyArray(Schema.String)));
const events = Schema.decodeSync(Schema.Array(TraceEvent));

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

const checkout = { root: workspaceRoot, cache: process.env['CACHE_DIR'] };
const NX = fileURLToPath(import.meta.resolve('nx/bin/nx'));
const OWNERS = { GRAPH_PLUGINS: [join(checkout.root, 'products/developer/nx'), dirname(fileURLToPath(import.meta.resolve('@rasm/nx/package.json')))].join(delimiter), GRAPH_NX: dirname(fileURLToPath(import.meta.resolve('nx/package.json'))) };

// --- [TESTS] ---------------------------------------------------------------------------

it('starts no process or thread, reads or writes no files, and imports no heavy runtime from plugin code once warm', ({ scratch, workspace }) => {
    const runtime = scratch('nx-graph-');
    const trace = join(runtime, 'trace.jsonl');
    const cache = join(workspace.environment().NX_WORKSPACE_DATA_DIRECTORY, basename(nxFileMap));
    const graph = (env: NodeJS.ProcessEnv = {}) =>
        projects(execFileSync(...workspace.spawned(execPath, [NX, 'show', 'projects', '--json'], { cwd: checkout.root, env: { CACHE_DIR: checkout.cache, NX_ISOLATE_PLUGINS: 'false', NX_NATIVE_FILE_CACHE_DIRECTORY: join(runtime, 'native'), ...env }, encoding: 'utf-8', stdio: ['ignore', 'pipe', 'pipe'] }))).toSorted();
    const cold = graph();
    const warm = graph({ ...OWNERS, NODE_OPTIONS: `--import=${import.meta.resolve('#/trace')}`, GRAPH_TRACE: trace, GRAPH_CACHE: cache });
    const observed = events(readFileSync(trace, 'utf-8').trimEnd().split('\n'));

    expect(warm).toStrictEqual(cold);
    expect(observed).toContainEqual({ kind: 'readFileSync', what: cache, at: '', owned: false });
    expect(observed.filter(({ owned }) => owned)).toStrictEqual([]);
});
