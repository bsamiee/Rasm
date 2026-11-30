import { execFileSync } from 'node:child_process';
import { env, execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import type { ProjectGraph } from '@nx/devkit';
import { createNodes } from '@rasm/nx-workspace';
import { it, type Workspace, taskGraph } from '@rasm/testing/nx';
import { Option, Schema } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { createTaskHasher } from 'nx/src/hasher/create-task-hasher';
import { assert, describe, expect, vi } from 'vitest';

vi.mock(import('@nx/devkit/internal'), async (actual) => ({ ...(await actual()), workspaceDataDirectory: 'tmp/project-graph-cache' }));

// --- [CONSTANTS] -----------------------------------------------------------------------

const NX = fileURLToPath(import.meta.resolve('nx/bin/nx'));

const repository = {
    'package.json': '{ "name": "repo", "private": true }',
    'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"] } }',
    'docs/notes.md': 'Notes\n',
    '.github/workflows/ci.yml': 'on: push\n',
    '.github/actions/setup/action.yml': 'runs:\n    using: composite\n    steps: []\n',
};
const plugged = {
    'nx.json': '{ "plugins": ["@rasm/nx-workspace"] }',
    'package.json': '{ "name": "repo", "private": true }',
    '.github/workflows/ci.yml': 'on: push\n',
    '.config/mise.toml': '[tools]\n',
};

// --- [MODELS] --------------------------------------------------------------------------

const Explained = Schema.fromJsonString(Schema.Struct({ affected: Schema.Record(Schema.String, Schema.Array(Schema.Struct({ kind: Schema.String }))) })).annotate({
    description: 'The reasons nx affected --explain=stdout prints for each task a change reaches',
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const hashed = (workspace: Workspace, graph: ProjectGraph, task: string) => {
    const [project = '', target = ''] = task.split(':');
    const tasks = taskGraph(graph, [project], [target]);
    const found = tasks.tasks[task];
    assert(found !== undefined, `${task} is a task of the graph`);
    return createTaskHasher(graph, readNxJson(workspace.root)).hashTask(found, tasks, env);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('workspace root', () => {
    it.for([
        { case: '.github/workflows', files: { '.github/workflows/ci.yml': 'on: push\n' }, upgrades: ['upgrade', 'upgrade--jactionlint'] },
        { case: '.config/mise.toml', files: { '.config/mise.toml': '[tools]\n' }, upgrades: ['upgrade', 'upgrade--mise'] },
        { case: 'pixi.lock', files: { 'pixi.lock': 'version: 6\n' }, upgrades: ['upgrade', 'upgrade--pixi'] },
        { case: 'both', files: { '.github/workflows/ci.yml': 'on: push\n', '.config/mise.toml': '[tools]\n' }, upgrades: ['upgrade', 'upgrade--jactionlint', 'upgrade--mise'] },
        { case: 'neither', files: {}, upgrades: [] },
    ])('gives the root package.json project holding $case the upgrade targets $upgrades', async ({ files, upgrades }, { workspace }) => {
        const graph = await workspace.write({ 'package.json': '{ "name": "repo" }', ...files }).graph({ createNodes });

        expect(
            Object.keys(graph.nodes['repo']?.data.targets ?? {})
                .filter((target) => target.startsWith('upgrade'))
                .toSorted(),
        ).toStrictEqual(upgrades);
    });
});

describe('task hashes', () => {
    it.for([
        { task: 'repo:upgrade--jactionlint', edited: { '.github/workflows/ci.yml': 'on: [push, pull_request]\n' }, changes: true },
        { task: 'repo:upgrade--jactionlint', edited: { '.github/actions/setup/action.yml': 'runs:\n    using: composite\n    steps: [{ run: echo }]\n' }, changes: true },
        { task: 'repo:upgrade--jactionlint', edited: { '.github/workflows/release.yaml': 'on: release\n' }, changes: true },
        { task: 'repo:upgrade--jactionlint', edited: { 'docs/notes.md': 'More notes\n' }, changes: false },
        { task: 'repo:upgrade--jactionlint', edited: { 'tools/setup/action.yml': 'runs:\n    using: composite\n    steps: []\n' }, changes: false },
    ])('$task hash changes ($changes) after editing $edited', async ({ task, edited, changes }, { workspace }) => {
        const before = await hashed(workspace, await workspace.write(repository).graph({ createNodes }), task);

        const after = await hashed(workspace, await workspace.write(edited).graph({ createNodes }), task);

        expect(before.value === after.value).toBe(!changes);
    });
});

describe('affected selection', () => {
    it.for([
        { case: 'a deleted workflow', file: '.github/workflows/old.yml', affected: { 'repo:upgrade': [{ kind: 'input-file' }] } },
        { case: 'an edited mise file', file: '.config/mise.toml', affected: {} },
    ])('selects only the tasks reading $case, with no project configuration change', ({ file, affected }, { workspace }) => {
        workspace.install(import.meta.resolve('nx/package.json'), import.meta.resolve('@rasm/nx-workspace/package.json')).write(plugged);

        const printed = execFileSync(...workspace.spawned(execPath, [NX, 'affected', '-t', 'build,clean,upgrade', `--files=${file}`, '--explain=stdout'], { encoding: 'utf-8', stdio: ['ignore', 'pipe', 'pipe'] }));

        expect(Schema.decodeOption(Explained)(printed)).toStrictEqual(Option.some({ affected }));
    });
});
