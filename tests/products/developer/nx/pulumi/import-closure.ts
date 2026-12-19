import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { DependencyType, type ProjectGraph } from '@nx/devkit';
import pulumi from '@rasm/nx-pulumi';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BUILT = { targets: { build: { command: 'true' } } };
const MANIFESTS: Record.ReadonlyRecord<string, { readonly bin?: string; readonly exports?: object; readonly dependencies?: Record.ReadonlyRecord<string, string>; readonly metadata?: object }> = {
    shared: {},
    source: { exports: { '.': './index.ts', './*': './*.ts' } },
    sourced: { bin: './stacks.mjs', dependencies: { '@pulumi/pulumi': '*', source: 'workspace:*' } },
    layered: { bin: './stacks.mjs', dependencies: { '@pulumi/pulumi': '*', wrapper: 'workspace:*' } },
    wrapper: { exports: { '.': './index.ts' }, dependencies: { shared: 'workspace:*' } },
    typed: { exports: { '.': { types: './dist/index.d.ts', default: './index.ts' } } },
    conditioned: { bin: './stacks.mjs', dependencies: { '@pulumi/pulumi': '*', typed: 'workspace:*' } },
    infra: { bin: './stacks.mjs', dependencies: { '@pulumi/pulumi': '*', '@pulumi/cloudflare': '*', shared: 'workspace:*' }, metadata: { pulumi: { appConfig: 'hosting.config.ts' } } },
    site: {},
    chained: { bin: './stacks.mjs', dependencies: { '@pulumi/pulumi': '*', infra: 'workspace:*' } },
    compiled: { bin: 'dist/stacks.js', dependencies: { '@pulumi/pulumi': '*' } },
    app: { dependencies: { react: '*' } },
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
    ...Record.mapEntries(MANIFESTS, ({ metadata, ...manifest }, name) => [`packages/${name}/package.json`, Formatter.formatJson({ name, ...manifest, nx: { ...BUILT, metadata, implicitDependencies: Record.keys(Record.filter(manifest.dependencies ?? {}, (version) => version === 'workspace:*')) } })]),
    ...Record.mapEntries(
        Record.filter(MANIFESTS, ({ bin }) => bin !== undefined),
        (_, name) => [`packages/${name}/Pulumi.json`, Formatter.formatJson({ name, runtime: 'nodejs' })],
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
        ...graph,
        externalNodes: {
            ...graph.externalNodes,
            ...Record.mapEntries(versions, (version, packageName) => {
                const name = `npm:${packageName}`;
                return [name, { type: 'npm', name, data: { packageName, version, hash: `${packageName}@${version}` } }] as const;
            }),
        },
        dependencies: {
            ...graph.dependencies,
            ...Record.map(graph.nodes, (_, source) => [
                ...(graph.dependencies[source] ?? []),
                ...Record.keys(MANIFESTS[source]?.dependencies ?? {})
                    .filter((at) => at in versions)
                    .map((at) => ({ source, target: `npm:${at}`, type: DependencyType.static })),
            ]),
        },
    }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { test };
