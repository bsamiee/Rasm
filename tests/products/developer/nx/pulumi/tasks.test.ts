import { execFileSync } from 'node:child_process';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { DependencyType, type ProjectGraph } from '@nx/devkit';
import pulumi from '@rasm/nx-pulumi';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { describe, expect } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const BUILT = { targets: { build: { command: 'true' } } };
const MANIFESTS: Record.ReadonlyRecord<string, { readonly name: string; readonly bin?: string; readonly exports?: object; readonly dependencies?: Record.ReadonlyRecord<string, string>; readonly nx: object }> = {
    shared: { name: 'shared', nx: BUILT },
    source: { name: 'source', exports: { '.': './index.ts', './*': './*.ts' }, nx: BUILT },
    sourced: { name: 'sourced', bin: './stacks.mjs', dependencies: { '@pulumi/pulumi': '*', source: 'workspace:*' }, nx: { ...BUILT, implicitDependencies: ['source'] } },
    layered: { name: 'layered', bin: './stacks.mjs', dependencies: { '@pulumi/pulumi': '*', wrapper: 'workspace:*' }, nx: { ...BUILT, implicitDependencies: ['wrapper'] } },
    wrapper: { name: 'wrapper', exports: { '.': './index.ts' }, dependencies: { shared: 'workspace:*' }, nx: { ...BUILT, implicitDependencies: ['shared'] } },
    typed: { name: 'typed', exports: { '.': { types: './dist/index.d.ts', default: './index.ts' } }, nx: BUILT },
    conditioned: { name: 'conditioned', bin: './stacks.mjs', dependencies: { '@pulumi/pulumi': '*', typed: 'workspace:*' }, nx: { ...BUILT, implicitDependencies: ['typed'] } },
    infra: { name: 'infra', bin: './stacks.mjs', dependencies: { '@pulumi/pulumi': '*', '@pulumi/cloudflare': '*', shared: 'workspace:*' }, nx: { ...BUILT, implicitDependencies: ['shared'], metadata: { pulumi: { appConfig: 'hosting.config.ts' } } } },
    site: { name: 'site', nx: BUILT },
    chained: { name: 'chained', bin: './stacks.mjs', dependencies: { '@pulumi/pulumi': '*', infra: 'workspace:*' }, nx: { ...BUILT, implicitDependencies: ['infra'] } },
    compiled: { name: 'compiled', bin: 'dist/stacks.js', dependencies: { '@pulumi/pulumi': '*' }, nx: BUILT },
    app: { name: 'app', dependencies: { react: '*' }, nx: BUILT },
};
const STACKS = {
    'package.json': '{"name":"root","workspaces":["packages/*"]}',
    'node_modules/@pulumi/cloudflare/package.json': '{"name":"@pulumi/cloudflare","main":"index.js"}',
    'node_modules/@pulumi/cloudflare/index.js': 'export {};\n',
    'packages/site/hosting.config.ts': "import { mode } from '../shared/hosting.ts';\nexport default { mode };\n",
    'packages/shared/hosting.ts': "export const mode = 'edge';\n",
    'packages/infra/stacks.mjs': "import '@pulumi/cloudflare';\nimport 'shared';\nexport {};\n",
    'packages/sourced/stacks.mjs': "import 'source';\nexport {};\n",
    'packages/layered/stacks.mjs': "import 'wrapper';\nexport {};\n",
    'packages/source/index.ts': 'export {};\n',
    'packages/source/util.ts': 'export {};\n',
    'packages/wrapper/index.ts': "import 'shared';\nexport {};\n",
    'packages/typed/index.ts': 'export {};\n',
    'packages/conditioned/stacks.mjs': "import 'typed';\nexport {};\n",
    'packages/chained/stacks.mjs': 'export {};\n',
    ...Record.mapEntries(MANIFESTS, (manifest, name) => [`packages/${name}/package.json`, Formatter.formatJson(manifest)]),
    ...Record.mapEntries(
        Record.filter(MANIFESTS, ({ bin }) => bin !== undefined),
        ({ name }) => [`packages/${name}/Pulumi.json`, Formatter.formatJson({ name, runtime: 'nodejs' })],
    ),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const withExternalNodes = (graph: ProjectGraph, versions: Record.ReadonlyRecord<string, string>): ProjectGraph => ({
    nodes: graph.nodes,
    externalNodes: Record.mapEntries(versions, (version, name) => [`npm:${name}`, { type: 'npm', name: `npm:${name}`, data: { packageName: name, version, hash: `${name}@${version}` } }]),
    dependencies: {
        ...graph.dependencies,
        ...Record.fromIterableWith(Record.values(MANIFESTS), ({ name, dependencies = {} }) => [
            name,
            [
                ...(graph.dependencies[name] ?? []),
                ...Record.keys(dependencies)
                    .filter((at) => at in versions)
                    .map((at) => ({ source: name, target: `npm:${at}`, type: DependencyType.static })),
            ],
        ]),
    },
});

const hashed = ({ workspace, graph, versions, ...task }: { readonly workspace: Workspace; readonly graph: ProjectGraph; readonly project: string; readonly target: string; readonly versions: Record.ReadonlyRecord<string, string> }) => workspace.hashed({ ...task, graph: withExternalNodes(graph, versions) }, {});

// --- [COMPOSITION] ---------------------------------------------------------------------

const linkWorkspace = (workspace: Workspace) => workspace.install(...['shared', 'source', 'wrapper', 'typed'].map((name) => pathToFileURL(join(workspace.root, `packages/${name}/package.json`)).href));

const test = it.extend('stacks', { scope: 'file' }, async ({ fileWorkspace }) => ({ workspace: fileWorkspace, graph: await linkWorkspace(fileWorkspace.write(STACKS)).graph(pulumi) }));

describe('task order', () => {
    test.for([
        { task: 'infra:deploy', before: 'shared:build', runs: true },
        { task: 'infra:deploy', before: 'infra:build', runs: false },
        { task: 'compiled:deploy', before: 'compiled:build', runs: true },
        { task: 'sourced:deploy', before: 'source:build', runs: false },
        { task: 'layered:deploy', before: 'wrapper:build', runs: true },
        { task: 'chained:deploy', before: 'infra:deploy', runs: true },
    ])('$task runs $before first: $runs', ({ task, before, runs }, { stacks: { graph } }) => {
        const [project = '', target = ''] = task.split(':');

        const { dependencies } = Workspace.taskGraph({ graph, projects: [project], targets: [target] });

        expect(dependencies[task]?.some(({ id }) => id === before)).toBe(runs);
    });

    test('runs no build first of a package whose exports Node resolves to a tracked source file, a types condition naming untracked output', async ({ workspace }) => {
        const graph = await linkWorkspace(workspace.write(STACKS)).graph(pulumi);

        const resolved = execFileSync(...workspace.spawned(execPath, ['--input-type=module', '--eval', "console.log(import.meta.resolve('typed'))"], { cwd: join(workspace.root, 'packages/conditioned'), encoding: 'utf-8' }));
        const { dependencies } = Workspace.taskGraph({ graph, projects: ['conditioned'], targets: ['deploy'] });

        expect({ resolved: fileURLToPath(resolved.trim()), built: dependencies['conditioned:deploy']?.some(({ id }) => id === 'typed:build') }).toStrictEqual({ resolved: join(workspace.root, 'packages/typed/index.ts'), built: false });
    });
});

describe('what the program targets hash', () => {
    test('hashes for a hosted project the packages its program depends on and the import closure of its hosting config', async ({ stacks: { workspace, graph } }) => {
        const installed = withExternalNodes(graph, { '@pulumi/pulumi': '3.0.0', '@pulumi/cloudflare': '6.0.0', react: '19.0.0' });
        const { files } = await workspace.planned({ graph: installed, project: 'site', target: 'dry-run' });

        expect(files).toContain('packages/shared/package.json');
        expect(files).toContain('packages/shared/hosting.ts');
    });

    test.for([
        { case: 'package the program it runs imports', project: 'site', target: 'dry-run', moved: '@pulumi/cloudflare', changes: true },
        { case: 'package the program imports', project: 'infra', target: 'dry-run', moved: '@pulumi/cloudflare', changes: true },
        { case: 'package another project declares', project: 'infra', target: 'dry-run', moved: 'react', changes: false },
    ])('hashes $project:$target again after new release of $case: $changes', async ({ project, target, moved, changes }, { stacks: { workspace, graph } }) => {
        const installed = { '@pulumi/pulumi': '3.0.0', '@pulumi/cloudflare': '6.0.0', react: '19.0.0' };

        const [before, after] = await Promise.all([hashed({ workspace, graph, project, target, versions: installed }), hashed({ workspace, graph, project, target, versions: { ...installed, [moved]: '7.0.0' } })]);

        expect(before !== after).toBe(changes);
    });

    test('traces multiline imports across glob strings while skipping multiline type-only imports', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'package.json': '{"name":"root","workspaces":["packages/*"]}',
                'node_modules/@pulumi/cloudflare/package.json': '{"name":"@pulumi/cloudflare","main":"index.js"}',
                'node_modules/@pulumi/cloudflare/index.js': 'export const Zone = {};\n',
                'node_modules/react/package.json': '{"name":"react","main":"index.js"}',
                'node_modules/react/index.js': 'export {};\n',
                'packages/infra/Pulumi.json': '{"name":"infra","runtime":"nodejs"}',
                'packages/infra/package.json': Formatter.formatJson({ name: 'infra', bin: './stacks.ts', dependencies: { '@pulumi/pulumi': '*', '@pulumi/cloudflare': '*', react: '*' } }),
                'packages/infra/stacks.ts': ["import type {\n    ComponentType,\n} from 'react';", "const pattern = 'src/**/*.ts';", "import {\n    Zone,\n} from '@pulumi/cloudflare';", "const tail = '*/done';", 'export { pattern, tail, Zone };', 'export type Used = ComponentType;'].join('\n'),
            })
            .graph(pulumi);
        const installed = { '@pulumi/pulumi': '3.0.0', '@pulumi/cloudflare': '6.0.0', react: '19.0.0' };

        const [base, cloudflareMoved, reactMoved] = await Promise.all([
            hashed({ workspace, graph, project: 'infra', target: 'dry-run', versions: installed }),
            hashed({ workspace, graph, project: 'infra', target: 'dry-run', versions: { ...installed, '@pulumi/cloudflare': '7.0.0' } }),
            hashed({ workspace, graph, project: 'infra', target: 'dry-run', versions: { ...installed, react: '20.0.0' } }),
        ]);

        expect({ cloudflareChanged: base !== cloudflareMoved, reactChanged: base !== reactMoved }).toStrictEqual({ cloudflareChanged: true, reactChanged: false });
    });
});
