import { execFileSync } from 'node:child_process';
import { cpSync, globSync, readFileSync } from 'node:fs';
import { basename, delimiter, dirname, join } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { workspaceRoot } from '@nx/devkit';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Duration, Schema } from 'effect';
import { nxFileMap } from 'nx/src/project-graph/nx-deps-cache';
import { expect, inject } from 'vitest';
import { TraceEvent } from '#/trace-event';

// --- [OPERATIONS] ----------------------------------------------------------------------

const projects = Schema.decodeSync(Schema.fromJsonString(Schema.NonEmptyArray(Schema.String)));
const events = Schema.decodeSync(Schema.Array(TraceEvent));

// --- [FIXTURES] ------------------------------------------------------------------------

const checkout = { root: workspaceRoot, ...inject('inferences') };
const NX = fileURLToPath(import.meta.resolve('nx/bin/nx'));
const OWNERS = { GRAPH_PLUGINS: [join(checkout.root, 'products/developer/nx'), dirname(fileURLToPath(import.meta.resolve('@rasm/nx/package.json')))].join(delimiter), GRAPH_NX: dirname(fileURLToPath(import.meta.resolve('nx/package.json'))) };

const it = Workspace.it
    .extend(
        'graph',
        { scope: 'file' },
        ({ fileWorkspace }) =>
            (env: NodeJS.ProcessEnv = {}) =>
                projects(
                    execFileSync(
                        ...fileWorkspace.spawned(execPath, [NX, 'show', 'projects', '--json'], {
                            cwd: checkout.root,
                            env: { ...checkout.variables, NX_ISOLATE_PLUGINS: 'false', NX_NATIVE_FILE_CACHE_DIRECTORY: join(fileWorkspace.root, '.cache/native'), ...env },
                            encoding: 'utf-8',
                            stdio: ['ignore', 'pipe', 'pipe'],
                        }),
                    ),
                ).toSorted(),
    )
    .extend('inferred', { scope: 'file' }, ({ fileWorkspace, graph }) => {
        globSync('*.hash', { cwd: checkout.data }).forEach((name) => {
            cpSync(join(checkout.data, name), NxWorkspace.dataDirectory(fileWorkspace.root, name));
        });
        return graph();
    });

it.beforeAll(({ inferred }) => inferred, Duration.toMillis('2 minutes'));

// --- [TESTS] ---------------------------------------------------------------------------

it('starts no process or thread, reads or writes no files, and imports no heavy runtime from plugin code once warm', ({ inferred, fileWorkspace, graph }) => {
    const trace = join(fileWorkspace.root, 'trace.jsonl');
    const cache = NxWorkspace.dataDirectory(fileWorkspace.root, basename(nxFileMap));
    const warm = graph({ ...OWNERS, NODE_OPTIONS: `--import=${import.meta.resolve('#/trace')}`, GRAPH_TRACE: trace });
    const observed = events(readFileSync(trace, 'utf-8').trimEnd().split('\n'));

    expect(warm).toStrictEqual(inferred);
    expect(observed).toContainEqual({ kind: 'readFileSync', what: cache, at: '', owned: false });
    expect(observed.filter(({ owned }) => owned)).toStrictEqual([]);
});
