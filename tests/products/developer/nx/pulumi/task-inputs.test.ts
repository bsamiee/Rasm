import { readNxJson } from '@nx/devkit';
import { FsTree } from '@nx/devkit/internal';
import pulumi from '@rasm/nx-pulumi';
import { Formatter } from 'effect';
import { computeAffectedTasks } from 'nx/src/project-graph/affected/affected-tasks';
import { calculateFileChanges } from 'nx/src/project-graph/file-utils';
import { expect } from 'vitest';
import { test } from '#/pulumi-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const BUILT = { command: 'true', cache: true, inputs: ['{workspaceRoot}/shared/runtime.json'], outputs: ['{projectRoot}/dist'] };
const HOSTING = { nx: { metadata: { pulumi: { appConfig: 'hosting.config.ts' } } } };
const RELEASED = { '@pulumi/pulumi': '3.0.0', '@pulumi/cloudflare': '6.0.0', react: '19.0.0', '@typescript/native': '7.0.0' };
const WORKSPACES = { 'package.json': '{ "name": "root", "workspaces": ["packages/*"] }' };

const PROGRAM = {
    ...WORKSPACES,
    'packages/infra/package.json': Formatter.formatJson({ name: 'infra', main: './stacks.mjs', ...HOSTING }),
    'packages/infra/Pulumi.json': Formatter.formatJson({ name: 'infra', runtime: 'nodejs' }),
    'packages/infra/stacks.mjs': 'export {};\n',
    'packages/site/hosting.config.ts': 'export default {};\n',
    'shared/runtime.json': '{}',
    'shared/storybook.json': '{}',
};

// --- [TESTS] ---------------------------------------------------------------------------

test.for([
    { file: 'an input of its build', build: { build: BUILT }, touched: 'shared/runtime.json', affected: ['site:deploy'] },
    { file: 'an input of a build no deploy waits on', build: { build: BUILT, 'build-storybook': { ...BUILT, inputs: ['{workspaceRoot}/shared/storybook.json'] } }, touched: 'shared/storybook.json', affected: [] },
])('affects the deploy of a hosted package after an edit to $file: $affected', async ({ build, touched, affected }, { workspace }) => {
    const graph = await workspace.write({ ...PROGRAM, 'packages/site/package.json': Formatter.formatJson({ name: 'site', nx: { targets: build } }) }).graph(pulumi);

    const { affectedTaskIds } = await computeAffectedTasks({ projectGraph: graph, nxJson: readNxJson(new FsTree(workspace.root, false)) ?? {}, targets: ['deploy'], touchedFiles: calculateFileChanges([touched]) });

    expect([...affectedTaskIds].filter((id) => id.startsWith('site:'))).toStrictEqual(affected);
});

test.for([
    { file: 'its own module', touched: 'packages/sourced/stacks.mjs', affected: ['sourced:deploy'] },
    { file: 'a library module it imports', touched: 'packages/source/index.ts', affected: ['sourced:deploy'] },
    { file: 'a module of that library it never imports', touched: 'packages/source/util.ts', affected: [] },
])('affects the deploy of a program after an edit to $file: $affected', async ({ touched, affected }, { stacks: { workspace, graph }, released }) => {
    const { affectedTaskIds } = await computeAffectedTasks({ projectGraph: released(graph, RELEASED), nxJson: readNxJson(new FsTree(workspace.root, false)) ?? {}, targets: ['deploy'], touchedFiles: calculateFileChanges([touched]) });

    expect([...affectedTaskIds]).toStrictEqual(affected);
});

test('hashes for a hosted package the import closure of its hosting config and the packages its program imports, and no other package source', async ({ stacks: { workspace, graph }, released }) => {
    const { files } = await workspace.planned({ graph: released(graph, RELEASED), project: 'site', target: 'dry-run' });

    expect(['packages/shared/hosting.ts', 'packages/infra/stacks.mjs', 'packages/source/util.ts'].map((file) => files.includes(file))).toStrictEqual([true, true, false]);
});

test('hashes the program of a hosted package held in a folder with glob characters, and not the program its folder pattern also matches', async ({ workspace }) => {
    const graph = await workspace
        .write({
            ...WORKSPACES,
            'packages/[infra]/package.json': Formatter.formatJson({ name: 'infra', main: './stacks.mjs', nx: { name: 'stacks', ...HOSTING.nx } }),
            'packages/[infra]/Pulumi.json': PROGRAM['packages/infra/Pulumi.json'],
            'packages/[infra]/stacks.mjs': PROGRAM['packages/infra/stacks.mjs'],
            'packages/i/package.json': Formatter.formatJson({ name: 'other', main: './stacks.mjs' }),
            'packages/i/Pulumi.json': PROGRAM['packages/infra/Pulumi.json'],
            'packages/i/stacks.mjs': PROGRAM['packages/infra/stacks.mjs'],
            'packages/site/package.json': Formatter.formatJson({ name: 'site', nx: { targets: { build: { command: 'true' } } } }),
            'packages/site/hosting.config.ts': PROGRAM['packages/site/hosting.config.ts'],
        })
        .graph(pulumi);

    const { files } = await workspace.planned({ graph, project: 'site', target: 'install' });

    expect(['packages/[infra]/stacks.mjs', 'packages/i/stacks.mjs'].map((file) => files.includes(file))).toStrictEqual([true, false]);
});

test.for([
    { release: 'a package the program its host runs imports', project: 'site', packageName: '@pulumi/cloudflare', changes: true },
    { release: 'a package the program imports', project: 'infra', packageName: '@pulumi/cloudflare', changes: true },
    { release: 'a package another project declares', project: 'infra', packageName: 'react', changes: false },
])('hashes the dry-run of $project apart after a release of $release: $changes', async ({ project, packageName, changes }, { stacks: { workspace, graph }, released }) => {
    const [before, after] = await Promise.all([RELEASED, { ...RELEASED, [packageName]: '7.0.0' }].map((versions) => workspace.hashed({ graph: released(graph, versions), project, target: 'dry-run' }, {})));

    expect(before !== after).toBe(changes);
});

test.for([
    { release: 'the installed compiler package', packageName: '@typescript/native', changes: true },
    { release: 'a package codegen never runs', packageName: 'react', changes: false },
])('hashes codegen apart after a release of $release: $changes', async ({ packageName, changes }, { workspace, released }) => {
    const graph = await workspace
        .write({
            ...WORKSPACES,
            'packages/infra/package.json': Formatter.formatJson({ name: 'infra', main: './stacks.mjs', devDependencies: { '@typescript/native': '*' } }),
            'packages/infra/Pulumi.json': Formatter.formatJson({ name: 'infra', runtime: 'nodejs', packages: { provider: { source: 'terraform-provider', version: '1.0.0' } } }),
            'packages/infra/stacks.mjs': PROGRAM['packages/infra/stacks.mjs'],
            'packages/infra/node_modules/@typescript/native/package.json': '{ "name": "typescript", "version": "7.0.0", "exports": "./index.js", "bin": { "tsc": "./bin/tsc" } }',
            'packages/infra/node_modules/@typescript/native/index.js': 'export {};\n',
        })
        .install(import.meta.resolve('@types/node/package.json'), import.meta.resolve('@rasm/nx-pulumi/package.json'))
        .graph(pulumi);

    const [before, after] = await Promise.all([RELEASED, { ...RELEASED, [packageName]: '8.0.0' }].map((versions) => workspace.hashed({ graph: released(graph, versions), project: 'infra', target: 'codegen' }, {})));

    expect(before !== after).toBe(changes);
});
