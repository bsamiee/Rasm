import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import chrome from '@rasm/nx-chrome';
import { attach } from '@rasm/nx/executors/attach/executor';
import { packageArchive } from '@rasm/nx/executors/package/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { expect, vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const suite = (name: string, dependencies: object, media: boolean) => ({
    [`suites/${name}/package.json`]: Formatter.formatJson({ name, private: true, devDependencies: dependencies }),
    [`suites/${name}/project.json`]: Formatter.formatJson({ targets: { pack: { executor: 'nx:noop', outputs: [`{workspaceRoot}/.artifacts/media/${name}`] } } }),
    ...(media && { [`suites/${name}/store.media.ts`]: 'export {};\n' }),
});

const test = Workspace.it.extend('extension', ({ workspace }) => {
    workspace.write({
        '.gitignore': '.artifacts\n.bin\nnode_modules\n*.txt\n',
        'nx.json': '{ "release": { "projects": ["*"], "projectsRelationship": "independent" } }',
        'package.json': '{ "name": "repository", "private": true, "workspaces": ["clipper", "suites/*"] }',
        'clipper/package.json': '{ "name": "@acme/clipper" }',
        'clipper/project.json': '{ "name": "clipper", "targets": { "compile": { "executor": "nx:noop" } } }',
        'clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.4" }',
        ...suite('store-pages', { '@acme/clipper': 'workspace:*' }, true),
        ...suite('timings', { '@acme/clipper': 'workspace:*' }, false),
        ...suite('other-pages', {}, true),
    });
    return {
        dependencies: (graph: Parameters<typeof workspace.context>[0]['graph'], target: string) =>
            workspace
                .context({ graph, project: 'clipper', target })
                .taskGraph?.dependencies[`clipper:${target}`]?.map(({ id }) => id)
                .toSorted(),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

test.for([
    { build: 'build', options: {}, built: [] },
    { build: 'compile', options: { buildTargetName: 'compile' }, built: ['clipper:compile'] },
])('pack and install wait on the extension target named $build', async ({ options, built }, { workspace, extension }) => {
    const graph = await workspace.graph(chrome, options);

    expect([extension.dependencies(graph, 'pack'), extension.dependencies(graph, 'install')]).toStrictEqual([built, built]);
});

test('deploy and attach wait on the packs of the media suites depending on the extension', async ({ workspace, extension }) => {
    const graph = await workspace.graph(chrome);

    expect([extension.dependencies(graph, 'deploy'), extension.dependencies(graph, 'attach')]).toStrictEqual([
        ['clipper:pack', 'store-pages:pack'],
        ['clipper:pack', 'store-pages:pack'],
    ]);
});

test('attach uploads the archive with the visible images its media suites wrote', async ({ workspace }) => {
    vi.spyOn(console, 'log').mockReturnValue(undefined);
    workspace.commands({ gh: `if [ "$1 $2" = "api graphql" ]; then echo '[{"data":{"repository":{"release":{"tagName":"clipper@1.2.4","releaseAssets":{"nodes":[]}}}}}]'; exit; fi\nprintf '%s\\n' "$@" > uploaded.txt` });
    workspace
        .install(import.meta.resolve('@rasm/nx/package.json'))
        .write({
            '.artifacts/media/store-pages/media/small-promo-tile.png': 'image',
            '.artifacts/media/store-pages/media/screenshot-copy.png': 'image',
            '.artifacts/media/store-pages/media/.last-run.json': '{}',
            '.artifacts/media/timings/media/chart.png': 'image',
            '.artifacts/media/other-pages/media/screenshot-other.png': 'image',
        })
        .committed('clipper@1.2.4');
    const graph = await workspace.graph(chrome);

    await workspace.execute(packageArchive, { graph, project: 'clipper', target: 'pack' });
    await workspace.execute(attach, { graph, project: 'clipper', target: 'attach' });

    expect(readFileSync(join(workspace.root, 'uploaded.txt'), 'utf-8').trimEnd().split('\n')).toStrictEqual(['release', 'upload', 'clipper@1.2.4', '.artifacts/media/store-pages/media/screenshot-copy.png', '.artifacts/media/store-pages/media/small-promo-tile.png', 'clipper/clipper.zip']);
});

test('pack writes an archive named for the extension folder under the output path of its project', async ({ workspace }) => {
    const graph = await workspace.write({ 'clipper/project.json': '{ "name": "clipper-extension" }' }).graph(chrome, { outputPath: '.artifacts/{projectName}' });

    expect(Workspace.outputs({ graph, project: 'clipper-extension', target: 'pack' })).toStrictEqual(['.artifacts/clipper-extension/clipper.zip']);
});
