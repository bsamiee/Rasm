import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join, posix } from 'node:path';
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
const INFRA = { name: 'infra', bin: './stacks.mjs' };
const HOSTING = { nx: { metadata: { pulumi: { appConfig: 'hosting.config.ts' } } } };
const SITE = { 'packages/site/package.json': '{ "name": "site" }', 'packages/site/hosting.config.ts': 'export default {};\n' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const stacks = (root: string, manifest: { readonly name: string; readonly bin: string; readonly nx?: object }, source = 'export {};\n', packages?: object) => ({
    [posix.join(root, 'package.json')]: Formatter.formatJson(manifest),
    [posix.join(root, 'Pulumi.json')]: Formatter.formatJson({ name: INFRA.name, runtime: 'nodejs', packages }),
    [posix.join(root, manifest.bin)]: source,
});

const recorded = (manifest: Parameters<typeof stacks>[1]) => ({ ...WORKSPACES, ...stacks('packages/infra', manifest, "import { writeFileSync } from 'node:fs';\nwriteFileSync(new URL('ran.json', import.meta.url), JSON.stringify({ cwd: process.cwd(), argv: process.argv.slice(2) }));\n") });

const before = (workspace: Workspace, task: Parameters<Workspace['context']>[0]) =>
    workspace
        .context(task)
        .taskGraph?.dependencies[`${task.project}:${task.target}`]?.map(({ id }) => id)
        .toSorted();

// --- [COMPOSITION] ---------------------------------------------------------------------

test.for([
    { run: 'dry-run of a program', files: recorded({ ...INFRA, ...HOSTING }), project: 'infra', target: 'dry-run', argv: ['deploy', '--operation=preview'] },
    { run: 'deploy of a package a program hosts', files: { ...recorded({ ...INFRA, ...HOSTING }), ...SITE }, project: 'site', target: 'deploy', argv: ['deploy', '--app-config=hosting.config.ts'] },
    { run: 'deploy of a program whose path the shell would split', files: recorded({ ...INFRA, bin: './my stacks.mjs' }), project: 'infra', target: 'deploy', argv: ['deploy'] },
])('runs the program from packages/$project with $argv for the $run', async ({ files, project, target, argv }, { workspace }) => {
    const graph = await workspace.write(files).graph(pulumi);

    await expect(workspace.execute(runCommandsExecutor, { graph, project, target })).resolves.toMatchObject({ success: true });
    expect(readFileSync(join(workspace.root, 'packages/infra/ran.json'), 'utf-8')).toBe(Formatter.formatJson({ cwd: join(workspace.root, 'packages', project), argv }));
});

test.for([
    { project: 'infra', program: 'a plain JavaScript entry importing a package with no source export', prerequisites: ['shared:build'] },
    { project: 'compiled', program: 'an entry emitted by the build', prerequisites: ['compiled:build'] },
    { project: 'sourced', program: 'a package whose exports Node resolves to tracked sources', prerequisites: [] },
    { project: 'layered', program: 'a source-exporting package importing a package that needs building', prerequisites: ['shared:build', 'wrapper:build'] },
    { project: 'chained', program: 'a program dependent on another deployment and its build', prerequisites: ['infra:deploy', 'shared:build'] },
])('schedules $prerequisites before deploying $project with $program', ({ project, prerequisites }, { stacks: { workspace, graph } }) => {
    const planned = workspace.context({ graph, project, target: 'deploy' }).taskGraph;

    expect(Object.keys(planned?.tasks ?? {}).toSorted()).toStrictEqual([`${project}:deploy`, ...prerequisites].toSorted());
});

test('builds nothing before a program importing a package whose types condition names untracked output and whose default Node resolves to a tracked source', ({ stacks: { workspace, graph } }) => {
    const resolved = execFileSync(...workspace.spawned(execPath, ['--input-type=module', '--eval', "console.log(import.meta.resolve('typed'))"], { cwd: join(workspace.root, 'packages/conditioned'), encoding: 'utf-8' }));

    expect([fileURLToPath(resolved.trim()), before(workspace, { graph, project: 'conditioned', target: 'deploy' })?.includes('typed:build')]).toStrictEqual([join(workspace.root, 'packages/typed/index.ts'), false]);
});

test('runs the hosted package after the codegen of its program, building it first for install and deploy alone', async ({ workspace }) => {
    const graph = await workspace
        .write({ ...WORKSPACES, ...SITE, ...stacks('packages/infra', { ...INFRA, ...HOSTING }, undefined, { provider: { source: 'terraform-provider', version: '1.0.0' } }), 'packages/site/package.json': Formatter.formatJson({ name: 'site', nx: { targets: { build: { command: 'true' } } } }) })
        .graph(pulumi);

    expect(['install', 'deploy', 'dry-run'].map((target) => before(workspace, { graph, project: 'site', target }))).toStrictEqual([['infra:codegen', 'infra:install', 'site:build'], ['infra:codegen', 'site:build'], ['infra:codegen']]);
});

test.for([
    { held: 'a folder holding glob characters and an Nx name apart from its package name', files: { ...stacks('packages/[infra]', { ...INFRA, nx: { name: 'stacks', ...HOSTING.nx } }), ...stacks('packages/i', { ...INFRA, name: 'other' }) }, program: 'stacks' },
    { held: 'a project.json naming it apart from its package', files: { 'tools/cloud/project.json': '{ "name": "cloud-infra" }', ...stacks('tools/cloud', { ...INFRA, name: '@scope/infra', ...HOSTING }) }, program: 'cloud-infra' },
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
            ...stacks('packages/infra', { ...INFRA, ...HOSTING }),
            'packages/site/package.json': Formatter.formatJson({ name: 'site', nx: { targets: { build: { executor: 'nx:noop', dependsOn: [{ target: 'build--*' }] }, 'build--vite': { command: 'true', outputs: ['{projectRoot}/dist'] } } } }),
        })
        .graph(pulumi);

    expect(before(workspace, { graph, project: 'site', target: 'deploy' })).toStrictEqual(['site:build']);
});
