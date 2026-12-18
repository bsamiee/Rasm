import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { DependencyType, type ProjectGraph } from '@nx/devkit';
import pulumi from '@rasm/nx-pulumi';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';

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
    'package.json': '{ "name": "root", "workspaces": ["packages/*"] }',
    'node_modules/@pulumi/cloudflare/package.json': '{ "name": "@pulumi/cloudflare", "main": "index.js" }',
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

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = Workspace.it
    .extend('stacks', { scope: 'file' }, async ({ fileWorkspace }) => ({
        workspace: fileWorkspace,
        graph: await fileWorkspace
            .write(STACKS)
            .install(...['shared', 'source', 'wrapper', 'typed'].map((name) => pathToFileURL(join(fileWorkspace.root, `packages/${name}/package.json`)).href))
            .graph(pulumi),
    }))
    .extend('released', () => (graph: ProjectGraph, versions: Record.ReadonlyRecord<string, string>): ProjectGraph => ({
        nodes: graph.nodes,
        externalNodes: Record.mapEntries(versions, (version, name) => [`npm:${name}`, { type: 'npm', name: `npm:${name}`, data: { packageName: name, version, hash: `${name}@${version}` } }]),
        dependencies: {
            ...graph.dependencies,
            ...Record.map(
                Record.filter(MANIFESTS, (_, name) => name in graph.nodes),
                ({ name, dependencies = {} }) => [
                    ...(graph.dependencies[name] ?? []),
                    ...Record.keys(dependencies)
                        .filter((at) => at in versions)
                        .map((at) => ({ source: name, target: `npm:${at}`, type: DependencyType.static })),
                ],
            ),
        },
    }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { test };
