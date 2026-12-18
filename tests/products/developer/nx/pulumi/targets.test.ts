import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { runCommandsExecutor } from '@nx/devkit/internal';
import pulumi from '@rasm/nx-pulumi';
import type { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { expect } from 'vitest';
import { test } from '#/import-closure';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORKSPACES = { 'package.json': '{ "name": "root", "workspaces": ["packages/*"] }' };
const PROJECT = '{ "name": "infra", "runtime": "nodejs" }';
const HOSTING = { nx: { metadata: { pulumi: { appConfig: 'hosting.config.ts' } } } };
const RECORDING = "import { writeFileSync } from 'node:fs';\nwriteFileSync(new URL('ran.json', import.meta.url), JSON.stringify({ cwd: process.cwd(), argv: process.argv.slice(2) }));\n";
const RECORDED = { ...WORKSPACES, 'packages/infra/Pulumi.json': PROJECT, 'packages/infra/package.json': Formatter.formatJson({ name: 'infra', bin: './stacks.mjs', ...HOSTING }), 'packages/infra/stacks.mjs': RECORDING };
const SITE = { 'packages/site/package.json': '{ "name": "site" }', 'packages/site/hosting.config.ts': 'export default {};\n' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const before = (workspace: Workspace, task: Parameters<Workspace['context']>[0]) =>
    workspace
        .context(task)
        .taskGraph?.dependencies[`${task.project}:${task.target}`]?.map(({ id }) => id)
        .toSorted();

// --- [COMPOSITION] ---------------------------------------------------------------------

test.for([
    { run: 'dry-run of a program', files: RECORDED, project: 'infra', target: 'dry-run', cwd: 'infra', argv: ['deploy', '--operation=preview'] },
    { run: 'deploy of a package a program hosts', files: { ...RECORDED, ...SITE }, project: 'site', target: 'deploy', cwd: 'site', argv: ['deploy', '--app-config=hosting.config.ts'] },
    { run: 'deploy of a program whose path the shell would split', files: { ...RECORDED, 'packages/infra/package.json': Formatter.formatJson({ name: 'infra', bin: './my stacks.mjs' }), 'packages/infra/my stacks.mjs': RECORDING }, project: 'infra', target: 'deploy', cwd: 'infra', argv: ['deploy'] },
])('runs the program from packages/$cwd with $argv for the $run', async ({ files, project, target, cwd, argv }, { workspace }) => {
    const graph = await workspace.write(files).graph(pulumi);

    await expect(workspace.execute(runCommandsExecutor, { graph, project, target })).resolves.toMatchObject({ success: true });
    expect(readFileSync(join(workspace.root, 'packages/infra/ran.json'), 'utf-8')).toBe(Formatter.formatJson({ cwd: join(workspace.root, 'packages', cwd), argv }));
});

test.for([
    { task: 'infra', program: 'a workspace package it imports', build: 'shared', runs: true },
    { task: 'infra', program: 'its own plain JavaScript entry', build: 'infra', runs: false },
    { task: 'compiled', program: 'its own compiled entry', build: 'compiled', runs: true },
    { task: 'sourced', program: 'a package whose exports Node resolves to tracked sources', build: 'source', runs: false },
    { task: 'layered', program: 'a package importing another', build: 'wrapper', runs: true },
])('builds $program before the $task deploy: $runs', ({ task, build, runs }, { stacks: { workspace, graph } }) => {
    expect(before(workspace, { graph, project: task, target: 'deploy' })?.includes(`${build}:build`)).toBe(runs);
});

test('deploys a program after the program it depends on', ({ stacks: { workspace, graph } }) => {
    expect(before(workspace, { graph, project: 'chained', target: 'deploy' })).toContain('infra:deploy');
});

test('builds nothing before a program importing a package whose types condition names untracked output and whose default Node resolves to a tracked source', ({ stacks: { workspace, graph } }) => {
    const resolved = execFileSync(...workspace.spawned(execPath, ['--input-type=module', '--eval', "console.log(import.meta.resolve('typed'))"], { cwd: join(workspace.root, 'packages/conditioned'), encoding: 'utf-8' }));

    expect([fileURLToPath(resolved.trim()), before(workspace, { graph, project: 'conditioned', target: 'deploy' })?.includes('typed:build')]).toStrictEqual([join(workspace.root, 'packages/typed/index.ts'), false]);
});

test('runs the hosted package after the codegen of its program, building it first for install and deploy alone', async ({ workspace }) => {
    const graph = await workspace
        .write({
            ...WORKSPACES,
            ...SITE,
            'packages/infra/package.json': Formatter.formatJson({ name: 'infra', bin: './stacks.mjs', ...HOSTING }),
            'packages/infra/Pulumi.json': Formatter.formatJson({ name: 'infra', runtime: 'nodejs', packages: { provider: { source: 'terraform-provider', version: '1.0.0' } } }),
            'packages/infra/stacks.mjs': 'export {};\n',
            'packages/site/package.json': Formatter.formatJson({ name: 'site', nx: { targets: { build: { command: 'true' } } } }),
        })
        .graph(pulumi);

    expect(['install', 'deploy', 'dry-run'].map((target) => before(workspace, { graph, project: 'site', target }))).toStrictEqual([['infra:codegen', 'infra:install', 'site:build'], ['infra:codegen', 'site:build'], ['infra:codegen']]);
});

test.for([
    {
        held: 'a folder holding glob characters and an Nx name apart from its package name',
        files: {
            'packages/[infra]/package.json': Formatter.formatJson({ name: 'infra', bin: './stacks.mjs', nx: { name: 'stacks', ...HOSTING.nx } }),
            'packages/[infra]/Pulumi.json': PROJECT,
            'packages/[infra]/stacks.mjs': 'export {};\n',
            'packages/i/package.json': Formatter.formatJson({ name: 'other', bin: './stacks.mjs' }),
            'packages/i/Pulumi.json': PROJECT,
            'packages/i/stacks.mjs': 'export {};\n',
        },
        program: 'stacks',
    },
    {
        held: 'a project.json naming it apart from its package',
        files: { 'tools/cloud/project.json': '{ "name": "cloud-infra" }', 'tools/cloud/package.json': Formatter.formatJson({ name: '@scope/infra', bin: './stacks.mjs', ...HOSTING }), 'tools/cloud/stacks.mjs': 'export {};\n', 'tools/cloud/Pulumi.json': PROJECT },
        program: 'cloud-infra',
    },
])('installs a hosted package after the program held in $held, found once the program joins a cached graph', async ({ files, program }, { workspace }) => {
    const cached = await workspace.write({ ...WORKSPACES, ...SITE, 'packages/site/package.json': Formatter.formatJson({ name: 'site', nx: { targets: { build: { command: 'true' } } } }) }).graph(pulumi);

    const graph = await workspace.write(files).graph(pulumi, undefined, cached);

    expect(before(workspace, { graph, project: 'site', target: 'install' })).toStrictEqual([`${program}:install`, 'site:build'].toSorted());
});

test('deploys a hosted package after the Nx noop build aggregating its builds', async ({ workspace }) => {
    const graph = await workspace
        .write({
            ...WORKSPACES,
            ...SITE,
            'packages/infra/package.json': Formatter.formatJson({ name: 'infra', bin: './stacks.mjs', ...HOSTING }),
            'packages/infra/stacks.mjs': 'export {};\n',
            'packages/infra/Pulumi.json': PROJECT,
            'packages/site/package.json': Formatter.formatJson({ name: 'site', nx: { targets: { build: { executor: 'nx:noop', dependsOn: [{ target: 'build--*' }] }, 'build--vite': { command: 'true', outputs: ['{projectRoot}/dist'] } } } }),
        })
        .graph(pulumi);

    expect(before(workspace, { graph, project: 'site', target: 'deploy' })).toStrictEqual(['site:build']);
});
