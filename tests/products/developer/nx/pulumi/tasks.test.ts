import { execFileSync } from 'node:child_process';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import type { ProjectGraph } from '@nx/devkit';
import { createNodes } from '@rasm/nx-pulumi';
import { it as nx, taskGraph, type Workspace } from '@rasm/testing/nx';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BUILT = { targets: { build: { dependsOn: [{ target: 'build--*', params: 'forward' }] }, 'build--tsc': { command: 'true' } } };
const MANIFESTS: Readonly<Record<string, { readonly name: string; readonly bin?: string; readonly exports?: object; readonly dependencies?: Readonly<Record<string, string>>; readonly nx: object }>> = {
    shared: { name: 'shared', nx: BUILT },
    source: { name: 'source', exports: { '.': './index.ts', './*': './*.ts' }, nx: BUILT },
    sourced: { name: 'sourced', bin: './stacks.mjs', dependencies: { '@pulumi/pulumi': '*', source: 'workspace:*' }, nx: { ...BUILT, implicitDependencies: ['source'] } },
    layered: { name: 'layered', bin: './stacks.mjs', dependencies: { '@pulumi/pulumi': '*', wrapper: 'workspace:*' }, nx: { ...BUILT, implicitDependencies: ['wrapper'] } },
    wrapper: { name: 'wrapper', exports: { '.': './index.ts' }, dependencies: { shared: 'workspace:*' }, nx: { ...BUILT, implicitDependencies: ['shared'] } },
    typed: { name: 'typed', exports: { '.': { types: './dist/index.d.ts', default: './index.ts' } }, nx: BUILT },
    conditioned: { name: 'conditioned', bin: './stacks.mjs', dependencies: { '@pulumi/pulumi': '*', typed: 'workspace:*' }, nx: { ...BUILT, implicitDependencies: ['typed'] } },
    infra: { name: 'infra', bin: './stacks.mjs', dependencies: { '@pulumi/pulumi': '*', '@pulumi/cloudflare': '*', shared: 'workspace:*' }, nx: { ...BUILT, implicitDependencies: ['shared'], metadata: { pulumi: { hosts: 'hosting.config.ts' } } } },
    site: { name: 'site', nx: BUILT },
    chained: { name: 'chained', bin: './stacks.mjs', dependencies: { '@pulumi/pulumi': '*', infra: 'workspace:*' }, nx: { ...BUILT, implicitDependencies: ['infra'] } },
    compiled: { name: 'compiled', bin: 'dist/stacks.js', dependencies: { '@pulumi/pulumi': '*' }, nx: { ...BUILT, metadata: { pulumi: { hosts: 'compiled.config.ts' } } } },
    app: { name: 'app', dependencies: { react: '*' }, nx: BUILT },
};
const STACKS = {
    'package.json': '{"name":"root","workspaces":["packages/*"]}',
    'packages/site/hosting.config.ts': 'export default {};\n',
    'packages/app/compiled.config.ts': 'export default {};\n',
    'packages/infra/stacks.mjs': 'export {};\n',
    'packages/sourced/stacks.mjs': 'export {};\n',
    'packages/layered/stacks.mjs': 'export {};\n',
    'packages/source/index.ts': 'export {};\n',
    'packages/source/util.ts': 'export {};\n',
    'packages/wrapper/index.ts': 'export {};\n',
    'packages/typed/index.ts': 'export {};\n',
    'packages/conditioned/stacks.mjs': 'export {};\n',
    'packages/chained/stacks.mjs': 'export {};\n',
    ...Object.fromEntries(Object.entries(MANIFESTS).map(([name, manifest]) => [`packages/${name}/package.json`, JSON.stringify(manifest)])),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const hashed = (workspace: Workspace, graph: ProjectGraph, project: string, target: string, versions: Readonly<Record<string, string>>) => {
    const installed: ProjectGraph = {
        nodes: graph.nodes,
        externalNodes: Object.fromEntries(Object.entries(versions).map(([name, version]) => [`npm:${name}`, { type: 'npm', name: `npm:${name}`, data: { packageName: name, version, hash: `${name}@${version}` } }])),
        dependencies: {
            ...graph.dependencies,
            ...Object.fromEntries(
                Object.values(MANIFESTS).map(({ name, dependencies = {} }) => [
                    name,
                    [
                        ...(graph.dependencies[name] ?? []),
                        ...Object.keys(dependencies)
                            .filter((at) => at in versions)
                            .map((at) => ({ source: name, target: `npm:${at}`, type: 'static' })),
                    ],
                ]),
            ),
        },
    };
    return workspace.hashed(installed, project, target, undefined, {});
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = nx.extend('stacks', { scope: 'file' }, async ({ fileWorkspace }) => ({ workspace: fileWorkspace, graph: await fileWorkspace.write(STACKS).graph({ createNodes }) }));

describe('task order', () => {
    it.for([
        { task: 'infra:deploy--pulumi', before: 'shared:build--tsc', runs: true },
        { task: 'infra:deploy--pulumi', before: 'infra:build--tsc', runs: false },
        { task: 'site:deploy--pulumi', before: 'infra:deploy--pulumi', runs: true },
        { task: 'site:install--pulumi', before: 'infra:install--pulumi', runs: true },
        { task: 'site:deploy--pulumi', before: 'site:build--tsc', runs: true },
        { task: 'compiled:deploy--pulumi', before: 'compiled:build--tsc', runs: true },
        { task: 'app:deploy--pulumi', before: 'compiled:deploy--pulumi', runs: true },
        { task: 'sourced:deploy--pulumi', before: 'source:build--tsc', runs: false },
        { task: 'layered:deploy--pulumi', before: 'wrapper:build--tsc', runs: true },
        { task: 'chained:deploy--pulumi', before: 'infra:deploy--pulumi', runs: true },
    ])('$task runs $before first: $runs', ({ task, before, runs }, { stacks: { graph } }) => {
        const [project = '', target = ''] = task.split(':');

        const { dependencies } = taskGraph(graph, [project], [target]);

        expect(dependencies[task]?.some(({ id }) => id === before)).toBe(runs);
    });

    it('runs no build first of a package whose exports Node resolves to a tracked source file, a types condition naming untracked output', async ({ workspace }) => {
        const graph = await workspace
            .write(STACKS)
            .install(pathToFileURL(join(workspace.root, 'packages/typed/package.json')).href)
            .graph({ createNodes });

        const resolved = execFileSync(...workspace.spawned(execPath, ['--input-type=module', '--eval', "console.log(import.meta.resolve('typed'))"], { cwd: join(workspace.root, 'packages/conditioned'), encoding: 'utf-8' }));
        const { dependencies } = taskGraph(graph, ['conditioned'], ['deploy--pulumi']);

        expect({ resolved: fileURLToPath(resolved.trim()), built: dependencies['conditioned:deploy--pulumi']?.some(({ id }) => id === 'typed:build--tsc') }).toStrictEqual({ resolved: join(workspace.root, 'packages/typed/index.ts'), built: false });
    });

    it('previews with no task run first, so a preview applies no stack it depends on', ({ stacks: { graph } }) => {
        const { dependencies } = taskGraph(graph, ['site', 'app'], ['dry-run--pulumi']);

        expect([dependencies['site:dry-run--pulumi'], dependencies['app:dry-run--pulumi']]).toStrictEqual([[], []]);
    });
});

describe('what a hosted project hashes of the program it runs', () => {
    it.for([
        { project: 'site', target: 'deploy--pulumi', file: 'packages/infra/stacks.mjs', covered: true },
        { project: 'site', target: 'dry-run--pulumi', file: 'packages/shared/package.json', covered: true },
        { project: 'app', target: 'deploy--pulumi', file: 'packages/infra/stacks.mjs', covered: false },
    ])('$project:$target hashes $file: $covered', async ({ project, target, file, covered }, { stacks: { workspace, graph } }) => {
        const { files } = await workspace.planned(graph, project, target);

        expect(files.includes(file)).toBe(covered);
    });
});

describe('what the program targets hash', () => {
    it.for([
        { case: 'a package the program it runs declares', project: 'site', target: 'dry-run--pulumi', moved: '@pulumi/cloudflare', changes: true },
        { case: 'a package the program declares', project: 'infra', target: 'dry-run--pulumi', moved: '@pulumi/cloudflare', changes: true },
        { case: 'a package another project declares', project: 'infra', target: 'dry-run--pulumi', moved: 'react', changes: false },
    ])('hashes $project:$target again after a new release of $case: $changes', async ({ project, target, moved, changes }, { stacks: { workspace, graph } }) => {
        const installed = { '@pulumi/pulumi': '3.0.0', '@pulumi/cloudflare': '6.0.0', react: '19.0.0' };

        const [before, after] = await Promise.all([hashed(workspace, graph, project, target, installed), hashed(workspace, graph, project, target, { ...installed, [moved]: '7.0.0' })]);

        expect(before !== after).toBe(changes);
    });
});
