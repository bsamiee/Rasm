import { execFileSync } from 'node:child_process';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { createNodes } from '@rasm/nx-workspace';
import { it } from '@rasm/testing/nx';
import { Option, Schema } from 'effect';
import { describe, expect } from 'vitest';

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

describe('override rows', () => {
    it.for([
        { case: 'the nx field of a package.json', file: 'lib/package.json', stated: { name: 'lib', nx: { targets: { 'check--tsc': { inputs: ['...', '{projectRoot}/stated/**'] } } } } },
        { case: 'a package.json beside the script it runs', file: 'lib/package.json', stated: { name: 'lib', scripts: { 'check--tsc': 'tsc' }, nx: { targets: { 'check--tsc': { dependsOn: ['^build'] } } } } },
        { case: 'a project.json', file: 'lib/project.json', stated: { name: 'lib', targets: { 'check--tsc': { inputs: ['...', '{projectRoot}/stated/**'] } } } },
    ])('hash into the verb target of their project where $case states them', async ({ file, stated }, { workspace }) => {
        const held = { ...repository, 'package.json': '{ "name": "repo", "private": true, "workspaces": ["lib"] }', 'lib/stated/one.txt': 'one\n' };
        const graph = await workspace.write({ ...held, [file]: JSON.stringify(stated) }).graph({ createNodes });
        const before = await workspace.hashed(graph, 'lib', 'check');

        const after = await workspace.hashed(await workspace.write({ 'lib/stated/one.txt': 'two\n' }).graph({ createNodes }), 'lib', 'check');

        expect([graph.nodes['lib']?.data.targets?.['check']?.dependsOn, before === after]).toStrictEqual([[{ target: 'check--*', params: 'forward' }], false]);
    });
});

describe('task hashes', () => {
    it.for([
        { project: 'repo', target: 'upgrade--jactionlint', edited: { '.github/workflows/ci.yml': 'on: [push, pull_request]\n' }, changes: true },
        { project: 'repo', target: 'upgrade--jactionlint', edited: { '.github/actions/setup/action.yml': 'runs:\n    using: composite\n    steps: [{ run: echo }]\n' }, changes: true },
        { project: 'repo', target: 'upgrade--jactionlint', edited: { '.github/workflows/release.yaml': 'on: release\n' }, changes: true },
        { project: 'repo', target: 'upgrade--jactionlint', edited: { 'docs/notes.md': 'More notes\n' }, changes: false },
        { project: 'repo', target: 'upgrade--jactionlint', edited: { 'tools/setup/action.yml': 'runs:\n    using: composite\n    steps: []\n' }, changes: false },
    ])('$project:$target hash changes ($changes) after editing $edited', async ({ project, target, edited, changes }, { workspace }) => {
        const before = await workspace.hashed(await workspace.write(repository).graph({ createNodes }), project, target);

        const after = await workspace.hashed(await workspace.write(edited).graph({ createNodes }), project, target);

        expect(before === after).toBe(!changes);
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
