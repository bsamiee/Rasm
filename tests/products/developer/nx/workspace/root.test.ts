import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-workspace';
import { upgrade } from '@rasm/nx-workspace/executors/upgrade/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Formatter, Record } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { computeAffectedTasks } from 'nx/src/project-graph/affected/affected-tasks';
import { calculateFileChanges } from 'nx/src/project-graph/file-utils';
import { describe, expect } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const repository = {
    'package.json': '{ "name": "repo", "private": true }',
    'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"] } }',
    '.github/workflows/ci.yml': 'on: push\n',
    '.github/actions/setup/action.yml': 'runs:\n    using: composite\n    steps: []\n',
};
const plugged = {
    'nx.json': '{ "plugins": ["@rasm/nx-workspace"] }',
    'package.json': '{ "name": "repo", "private": true }',
    '.github/workflows/ci.yml': 'on: push\n',
    '.config/mise.toml': '[tools]\n',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('workspace root', () => {
    it.for([
        { case: '.github/workflows', files: { '.github/workflows/ci.yml': 'on: push\n' }, upgrades: ['upgrade', 'upgrade--jactionlint'] },
        { case: 'nested action.yml', files: { 'tools/setup/action.yml': 'runs:\n    using: composite\n    steps: []\n' }, upgrades: ['upgrade', 'upgrade--jactionlint'] },
        { case: '.config/mise.toml', files: { '.config/mise.toml': '[tools]\n' }, upgrades: ['upgrade', 'upgrade--mise'] },
        { case: 'none of them', files: {}, upgrades: [] },
    ])('gives the root package.json project holding $case the upgrade targets $upgrades and always infers root clean with zero tags', async ({ files, upgrades }, { workspace }) => {
        const graph = await workspace.write({ 'package.json': '{ "name": "repo" }', ...files }).graph(plugin);
        const targets = graph.nodes['repo']?.data.targets ?? {};

        expect({
            upgrades: Record.keys(targets)
                .filter((target) => target.startsWith('upgrade'))
                .toSorted(),
            hasClean: 'clean' in targets,
            tags: graph.nodes['repo']?.data.tags ?? [],
        }).toStrictEqual({ upgrades, hasClean: true, tags: [] });
    });

    it('honors optional *TargetName overrides on root targets', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'package.json': '{ "name": "repo" }',
                '.config/mise.toml': '[tools]\n',
                '.github/workflows/ci.yml': 'on: push\n',
            })
            .graph(plugin, {
                checkMiseTargetName: 'verify-mise',
                fixTargetName: 'repair',
                cleanTargetName: 'purge',
                upgradeMiseTargetName: 'bump-mise',
                upgradeJactionlintTargetName: 'bump-actions',
            });

        expect({
            targets: Record.keys(graph.nodes['repo']?.data.targets ?? {}).toSorted(),
            bumpMiseDependsOn: graph.nodes['repo']?.data.targets?.['bump-mise']?.dependsOn,
        }).toStrictEqual({
            targets: ['bump-actions', 'bump-mise', 'purge', 'repair', 'verify-mise'],
            bumpMiseDependsOn: [{ projects: '*', target: 'upgrade--*', params: 'forward' }],
        });

        const custom = await workspace.graph(plugin, { upgradeMiseTargetName: 'upgrade--tools' });

        expect(custom.nodes['repo']?.data.targets?.['upgrade--tools']?.dependsOn).toStrictEqual([{ projects: '*', target: 'upgrade--!(tools)', params: 'forward' }]);
    });
});

describe('override rows', () => {
    it.for([
        { case: 'nx field of package.json', file: 'lib/package.json', stated: { name: 'lib', nx: { targets: { 'check--tsc': { inputs: ['...', '{projectRoot}/stated/**'] } } } } },
        { case: 'project.json', file: 'lib/project.json', stated: { name: 'lib', targets: { 'check--tsc': { inputs: ['...', '{projectRoot}/stated/**'] } } } },
    ])('hash into verb target of project where $case states them', async ({ file, stated }, { workspace }) => {
        const held = { ...repository, 'package.json': '{ "name": "repo", "private": true, "workspaces": ["lib"] }', 'lib/stated/one.txt': 'one\n' };
        const graph = await workspace.write({ ...held, [file]: Formatter.formatJson(stated) }).graph(plugin);
        const before = await workspace.hashed({ graph, project: 'lib', target: 'check' });

        const after = await workspace.hashed({ graph: await workspace.write({ 'lib/stated/one.txt': 'two\n' }).graph(plugin), project: 'lib', target: 'check' });

        expect([graph.nodes['lib']?.data.targets?.['check']?.dependsOn, before === after]).toStrictEqual([[{ target: 'check--*', params: 'forward' }], false]);
    });

    it('does not bridge package.json scripts or top-level targets into verb aggregates', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'package.json': '{ "name": "repo", "private": true, "workspaces": ["lib"] }',
                'lib/package.json': Formatter.formatJson({ name: 'lib', scripts: { 'check--custom': 'echo ok' }, targets: { 'check--raw': { command: 'true' } } }),
            })
            .graph(plugin);

        expect(graph.nodes['lib']?.data.targets?.['check']).toBeUndefined();
    });
});

describe('task hashes', () => {
    it.for([
        { edited: { '.github/workflows/ci.yml': 'on: [push, pull_request]\n' }, changes: true },
        { edited: { '.github/actions/setup/action.yml': 'runs:\n    using: composite\n    steps: [{ run: echo }]\n' }, changes: true },
        { edited: { '.github/workflows/release.yaml': 'on: release\n' }, changes: true },
        { edited: { 'tools/setup/action.yml': 'runs:\n    using: composite\n    steps: []\n' }, changes: true },
        { edited: { 'tools/setup/notes.txt': 'unrelated\n' }, changes: false },
    ])('upgrade--jactionlint hash changes ($changes) after editing $edited', async ({ edited, changes }, { workspace }) => {
        const before = await workspace.hashed({ graph: await workspace.write(repository).graph(plugin), project: 'repo', target: 'upgrade--jactionlint' });

        const after = await workspace.hashed({ graph: await workspace.write(edited).graph(plugin), project: 'repo', target: 'upgrade--jactionlint' });

        expect(before === after).toBe(!changes);
    });
});

describe('upgrade executor', () => {
    it.for([
        {
            mode: 'apply',
            options: {},
            locks: ['mise.ci-llvm', 'mise.ci', 'mise.ci-clangsharp'],
            commands: ['upgrade', 'lock --bump', '--env ci lock --bump', '--env ci-clangsharp lock --bump', '--env ci-llvm lock --bump'],
            hkAfter: 'amends "package://github.com/jdx/hk/releases/download/v1.14.0/hk@1.14.0#/Config.pkl"\n',
        },
        {
            mode: 'dryRun',
            options: { dryRun: true },
            locks: ['mise.ci'],
            commands: ['upgrade --dry-run', 'lock --bump --dry-run', '--env ci lock --bump --dry-run'],
            hkAfter: 'amends "package://github.com/jdx/hk/releases/download/v1.0.0/hk@1.0.0#/Config.pkl"\n',
        },
    ])('wires upgrade--mise to @rasm/nx-workspace:upgrade, which bumps each locked mise environment independently in parent-before-child order and syncs .config/hk.pkl under $mode', async ({ options, locks, commands, hkAfter }, { workspace }) => {
        const log = join(workspace.root, 'mise.log');
        Workspace.prependPath(join(workspace.root, '.bin'), {
            mise: `if [ "$1" = current ] && [ "$2" = hk ]; then printf '1.14.0\\n'; else printf '%s\\n' "$*" >> '${log}'; fi`,
        });
        const graph = await workspace
            .write({
                'package.json': '{ "name": "repo", "private": true }',
                '.config/mise.toml': '[tools]\nhk = "latest"\n',
                '.config/mise.lock': '',
                '.config/hk.pkl': 'amends "package://github.com/jdx/hk/releases/download/v1.0.0/hk@1.0.0#/Config.pkl"\n',
                ...Record.fromEntries(locks.map((lock) => [`.config/${lock}.lock`, ''] as const)),
            })
            .graph(plugin);

        expect(graph.nodes['repo']?.data.targets?.['upgrade--mise']?.executor).toBe('@rasm/nx-workspace:upgrade');
        await expect(workspace.execute(upgrade, { graph, project: 'repo', target: 'upgrade--mise' }, options)).resolves.toStrictEqual({ success: true });

        expect([readFileSync(log, 'utf-8').trim().split('\n'), readFileSync(join(workspace.root, '.config/hk.pkl'), 'utf-8')]).toStrictEqual([commands, hkAfter]);
    });
});

describe('affected selection', () => {
    it.for([
        { case: 'deleted workflow', file: '.github/workflows/old.yml', affected: new Set(['repo:upgrade']) },
        { case: 'edited mise file', file: '.config/mise.toml', affected: new Set<string>() },
    ])('selects only tasks reading $case, with no project configuration change', async ({ file, affected }, { workspace }) => {
        const projectGraph = await workspace.write(plugged).graph(plugin);
        const { affectedTaskIds } = await computeAffectedTasks({ projectGraph, nxJson: readNxJson(workspace.root), targets: ['build', 'clean', 'upgrade'], touchedFiles: calculateFileChanges([file]) });

        expect(affectedTaskIds).toStrictEqual(affected);
    });
});
