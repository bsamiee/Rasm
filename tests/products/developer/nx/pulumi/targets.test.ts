import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync } from 'node:fs';
import { join, posix } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import pulumi from '@rasm/nx-pulumi';
import { stackExecutor } from '@rasm/nx-pulumi/executors/stack/executor';
import type { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record, Schema } from 'effect';
import { expect } from 'vitest';
import { test } from '#/pulumi-workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeCheckpoint = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Struct({ checkpoint: Schema.Struct({ latest: Schema.Struct({ resources: Schema.Array(Schema.Struct({ outputs: Schema.Unknown })) }) }) })));

const before = (workspace: Workspace, task: Parameters<Workspace['context']>[0]) =>
    workspace
        .context(task)
        .taskGraph?.dependencies[`${task.project}:${task.target}`]?.map(({ id }) => id)
        .toSorted();

// --- [FIXTURES] ------------------------------------------------------------------------

const WORKSPACES = { 'package.json': '{ "name": "root", "workspaces": ["packages/*"] }' };
const INFRA = { name: 'infra', main: 'stacks.mjs' };
const PULUMI = Formatter.formatJson({ name: INFRA.name, runtime: 'nodejs' });
const HOSTING = { nx: { metadata: { pulumi: { appConfig: 'hosting.config.ts' } } } };
const SITE = { 'packages/site/package.json': '{ "name": "site" }', 'packages/site/hosting.config.ts': 'export default {};\n' };

const stacks = (root: string, manifest: { readonly name: string; readonly main: string; readonly nx?: object }, source = 'export {};\n', packages?: object) => ({
    [posix.join(root, 'package.json')]: Formatter.formatJson(manifest),
    [posix.join(root, 'Pulumi.json')]: Formatter.formatJson({ name: INFRA.name, runtime: 'nodejs', packages }),
    [posix.join(root, manifest.main)]: source,
});

// --- [TESTS] ---------------------------------------------------------------------------

test.for([
    { package: 'a Pulumi.json beside a main module', fields: { main: './stacks.mjs' }, program: true },
    { package: 'a Pulumi.json with no main module', fields: {}, program: false },
])('runs a package holding $package as a Pulumi program: $program', async ({ fields, program }, { workspace }) => {
    const graph = await workspace.write({ ...WORKSPACES, 'packages/program/package.json': Formatter.formatJson({ name: 'program', ...fields }), 'packages/program/Pulumi.json': PULUMI }).graph(pulumi);

    expect('deploy' in (graph.nodes['program']?.data.targets ?? {})).toBe(program);
});

test('hosts on a program each project holding at its root the config file the program names', async ({ workspace }) => {
    const graph = await workspace
        .write({
            ...WORKSPACES,
            'packages/infra/package.json': Formatter.formatJson({ ...INFRA, ...HOSTING }),
            'packages/infra/stacks.mjs': 'export {};\n',
            'packages/infra/Pulumi.json': PULUMI,
            'packages/site/package.json': '{ "name": "site" }',
            'packages/site/hosting.config.ts': 'export default {};\n',
            'packages/nested/package.json': '{ "name": "nested" }',
            'packages/nested/server/hosting.config.ts': 'export default {};\n',
            'packages/dependent/package.json': Formatter.formatJson({ name: 'dependent', dependencies: { infra: 'workspace:*' } }),
            'tools/marked/project.json': '{ "name": "marked" }',
            'tools/unlisted/hosting.config.ts': 'export default {};\n',
            ...Object.fromEntries(
                ['packages/silent', 'tools/marked', 'tools/unlisted'].flatMap((root) => [
                    [posix.join(root, 'package.json'), Formatter.formatJson({ ...INFRA, name: posix.basename(root) })],
                    [posix.join(root, 'Pulumi.json'), PULUMI],
                ]),
            ),
        })
        .graph(pulumi);

    expect(Record.mapEntries(graph.nodes, ({ data: { root, targets = {} } }) => [root, 'deploy' in targets])).toStrictEqual({ 'packages/infra': true, 'packages/site': true, 'packages/nested': false, 'packages/dependent': false, 'packages/silent': true, 'tools/marked': true });
});

test.for([
    { run: 'a program', project: 'infra', received: (root: string) => ({ scope: 'cloud', hosted: [join(root, 'packages/site/hosting.config.ts')] }) },
    { run: 'a package a program hosts', project: 'site', received: (root: string) => ({ scope: 'cloud', hosted: [], app: { config: join(root, 'packages/site/hosting.config.ts'), outputs: [join(root, 'packages/site/dist')] } }) },
])('applies, previews, and destroys the stack the program returns for $run', async ({ project, received }, { workspace }) => {
    const backend = join(workspace.root, 'state');
    const checkpoint = join(backend, '.pulumi/stacks/infra/dev.json');
    mkdirSync(backend);
    const env = { PULUMI_BACKEND_URL: pathToFileURL(backend).href, PULUMI_CONFIG_PASSPHRASE: '' };
    const program = `import { Effect } from ${Formatter.formatJson(import.meta.resolve('effect'))};\nexport const program = (run) => Effect.succeed({ name: 'dev', env: ${Formatter.formatJson(env)}, resources: Effect.succeed({ run }) });\n`;
    const site = Formatter.formatJson({ name: 'site', nx: { targets: { build: { command: 'true', outputs: ['{projectRoot}/dist'] } } } });
    const graph = await workspace.write({ ...WORKSPACES, ...stacks('packages/infra', { ...INFRA, main: 'my stacks.mjs', ...HOSTING }, program), ...SITE, 'packages/site/package.json': site }).graph(pulumi);

    await workspace.execute(stackExecutor, { graph, project, target: 'deploy' });
    const applied = readFileSync(checkpoint, 'utf-8');
    await workspace.execute(stackExecutor, { graph, project, target: 'dry-run' });
    const previewed = readFileSync(checkpoint, 'utf-8');
    await workspace.execute(stackExecutor, { graph, project, target: 'deploy' }, { operation: 'destroy' });

    expect(decodeCheckpoint(applied).checkpoint.latest.resources.map(({ outputs }) => outputs)).toStrictEqual([{ run: received(workspace.root) }]);
    expect([previewed, existsSync(checkpoint)]).toStrictEqual([applied, false]);
});

test.for([
    { project: 'infra', program: 'a plain JavaScript entry importing a package with no source export', prerequisites: ['shared:build'] },
    { project: 'compiled', program: 'an entry emitted by the build', prerequisites: ['compiled:build'] },
    { project: 'sourced', program: 'a package whose exports Node resolves to tracked sources', prerequisites: [] },
    { project: 'layered', program: 'a source-exporting package importing a package that needs building', prerequisites: ['shared:build'] },
    { project: 'chained', program: 'a program dependent on another deployment and its build', prerequisites: ['infra:deploy', 'shared:build'] },
])('schedules $prerequisites before deploying $project with $program', ({ project, prerequisites }, { stacks: { workspace, graph } }) => {
    const planned = workspace.context({ graph, project, target: 'deploy' }).taskGraph;

    expect(Object.keys(planned?.tasks ?? {}).toSorted()).toStrictEqual([`${project}:deploy`, ...prerequisites].toSorted());
});

test('builds nothing before a program importing a package whose types condition names untracked output and whose default Node resolves to a tracked source', ({ stacks: { workspace, graph } }) => {
    const resolved = execFileSync(...workspace.spawned(execPath, ['--input-type=module', '--eval', "console.log(import.meta.resolve('typed'))"], { cwd: join(workspace.root, 'packages/conditioned'), encoding: 'utf-8' }));

    expect([fileURLToPath(resolved.trim()), before(workspace, { graph, project: 'conditioned', target: 'deploy' })?.includes('typed:build')]).toStrictEqual([join(workspace.root, 'packages/typed/index.ts'), false]);
});

test('runs the hosted package after the codegen of its program and its own build, a preview included', async ({ workspace }) => {
    const graph = await workspace
        .write({ ...WORKSPACES, ...SITE, ...stacks('packages/infra', { ...INFRA, ...HOSTING }, undefined, { provider: { source: 'terraform-provider', version: '1.0.0' } }), 'packages/site/package.json': Formatter.formatJson({ name: 'site', nx: { targets: { build: { command: 'true' } } } }) })
        .install(import.meta.resolve('@rasm/nx-pulumi/package.json'))
        .graph(pulumi);

    expect(['install', 'deploy', 'dry-run'].map((target) => before(workspace, { graph, project: 'site', target }))).toStrictEqual([
        ['infra:codegen', 'infra:install', 'site:build'],
        ['infra:codegen', 'site:build'],
        ['infra:codegen', 'site:build'],
    ]);
});

test.for([
    { location: 'a folder holding glob characters and an Nx name apart from its package name', files: { ...stacks('packages/[infra]', { ...INFRA, nx: { name: 'stacks', ...HOSTING.nx } }), ...stacks('packages/i', { ...INFRA, name: 'other' }) }, program: 'stacks' },
    { location: 'a project.json naming it apart from its package', files: { 'tools/cloud/project.json': '{ "name": "cloud-infra" }', ...stacks('tools/cloud', { ...INFRA, name: '@scope/infra', ...HOSTING }) }, program: 'cloud-infra' },
])('installs a hosted package after the program held in $location, found once the program joins a cached graph', async ({ files, program }, { workspace }) => {
    const cached = await workspace.write({ ...WORKSPACES, ...SITE, 'packages/site/package.json': Formatter.formatJson({ name: 'site', nx: { targets: { build: { command: 'true' } } } }) }).graph(pulumi);

    const graph = await workspace.write(files).graph(pulumi, undefined, cached);

    expect(before(workspace, { graph, project: 'site', target: 'install' })).toStrictEqual([`${program}:install`, 'site:build'].toSorted());
});
