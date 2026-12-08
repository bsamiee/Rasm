import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import plugin from '@rasm/nx-workspace';
import { upgradeWorkspace } from '@rasm/nx-workspace/executors/upgrade';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Option, Record, Schema } from 'effect';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NX = fileURLToPath(import.meta.resolve('nx/bin/nx'));
const HK_PKL = (version: string) => `amends "package://github.com/jdx/hk/releases/download/v${version}/hk@${version}#/Config.pkl"\n\nimport "package://github.com/jdx/hk/releases/download/v${version}/hk@${version}#/Builtins.pkl"\n`;
const MISE_LOCK = (version: string) => `[[tools.hk]]\nversion = "${version}"\nbackend = "packslip:github.com/jdx/hk"\n`;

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

// --- [MODELS] --------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);
const Explained = Schema.fromJsonString(Schema.Struct({ affected: Schema.Record(Schema.String, Schema.Array(Schema.Struct({ kind: Schema.String }))) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('workspace root', () => {
    it.for([
        { case: '.github/workflows', files: { '.github/workflows/ci.yml': 'on: push\n' }, upgrades: ['upgrade', 'upgrade--jactionlint'] },
        { case: 'a nested action.yml', files: { 'tools/setup/action.yml': 'runs:\n    using: composite\n    steps: []\n' }, upgrades: ['upgrade', 'upgrade--jactionlint'] },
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
        { case: 'the nx field of a package.json', file: 'lib/package.json', stated: { name: 'lib', nx: { targets: { 'check--tsc': { inputs: ['...', '{projectRoot}/stated/**'] } } } } },
        { case: 'a project.json', file: 'lib/project.json', stated: { name: 'lib', targets: { 'check--tsc': { inputs: ['...', '{projectRoot}/stated/**'] } } } },
    ])('hash into the verb target of their project where $case states them', async ({ file, stated }, { workspace }) => {
        const held = { ...repository, 'package.json': '{ "name": "repo", "private": true, "workspaces": ["lib"] }', 'lib/stated/one.txt': 'one\n' };
        const graph = await workspace.write({ ...held, [file]: Schema.encodeSync(Json)(stated) }).graph(plugin);
        const before = await workspace.hashed({ graph, project: 'lib', target: 'check' });

        const after = await workspace.hashed({ graph: await workspace.write({ 'lib/stated/one.txt': 'two\n' }).graph(plugin), project: 'lib', target: 'check' });

        expect([graph.nodes['lib']?.data.targets?.['check']?.dependsOn, before === after]).toStrictEqual([[{ target: 'check--*', params: 'forward' }], false]);
    });

    it('does not bridge package.json scripts or top-level targets into verb aggregates', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'package.json': '{ "name": "repo", "private": true, "workspaces": ["lib"] }',
                'lib/package.json': Schema.encodeSync(Json)({ name: 'lib', scripts: { 'check--custom': 'echo ok' }, targets: { 'check--raw': { command: 'true' } } }),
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
    it('wires upgrade--mise to @rasm/nx-workspace:upgrade, bumps each locked mise environment independently in parent-before-child order, and syncs .config/hk.pkl with .config/mise.lock', async ({ workspace }) => {
        const log = join(workspace.root, 'mise.log');
        Workspace.prependPath(join(workspace.root, '.bin'), {
            mise: `printf '%s\\n' "$*" >> '${log}'\ncase "$*" in *"lock --bump"*) printf '%s\\n' '[[tools.hk]]' 'version = "2.16.1"' 'backend = "packslip:github.com/jdx/hk"' > '${join(workspace.root, '.config/mise.lock')}' ;; esac`,
        });
        const graph = await workspace
            .write({
                'package.json': '{ "name": "repo", "private": true }',
                '.config/mise.toml': '[tools]\nhk = "latest"\n',
                '.config/mise.lock': MISE_LOCK('2.15.0'),
                '.config/mise.ci-llvm.lock': '',
                '.config/mise.ci.lock': '',
                '.config/mise.ci-clangsharp.lock': '',
                '.config/hk.pkl': HK_PKL('2.15.0'),
            })
            .graph(plugin);

        expect(graph.nodes['repo']?.data.targets?.['upgrade--mise']?.executor).toBe('@rasm/nx-workspace:upgrade');
        await expect(workspace.execute(upgradeWorkspace, { graph, project: 'repo', target: 'upgrade--mise' })).resolves.toStrictEqual({ success: true });

        expect({
            commands: readFileSync(log, 'utf-8').trim().split('\n'),
            hkPkl: readFileSync(join(workspace.root, '.config/hk.pkl'), 'utf-8'),
        }).toStrictEqual({
            commands: ['upgrade', 'lock --bump', '--env ci lock --bump', '--env ci-clangsharp lock --bump', '--env ci-llvm lock --bump'],
            hkPkl: HK_PKL('2.16.1'),
        });
    });

    it('previews mise upgrades, per-env lock bumps, and hk.pkl updates without writing files in dryRun mode', async ({ workspace }) => {
        const log = join(workspace.root, 'mise.log');
        Workspace.prependPath(join(workspace.root, '.bin'), { mise: `printf '%s\\n' "$*" >> '${log}'` });
        const graph = await workspace
            .write({
                'package.json': '{ "name": "repo", "private": true }',
                '.config/mise.toml': '[tools]\nhk = "latest"\n',
                '.config/mise.lock': MISE_LOCK('2.16.1'),
                '.config/mise.ci.lock': '',
                '.config/hk.pkl': HK_PKL('2.15.0'),
            })
            .graph(plugin);

        await expect(workspace.execute(upgradeWorkspace, { graph, project: 'repo', target: 'upgrade--mise' }, { dryRun: true })).resolves.toStrictEqual({ success: true });

        expect({
            commands: readFileSync(log, 'utf-8').trim().split('\n'),
            hkPkl: readFileSync(join(workspace.root, '.config/hk.pkl'), 'utf-8'),
        }).toStrictEqual({
            commands: ['upgrade --dry-run', 'lock --bump --dry-run', '--env ci lock --bump --dry-run'],
            hkPkl: HK_PKL('2.15.0'),
        });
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
