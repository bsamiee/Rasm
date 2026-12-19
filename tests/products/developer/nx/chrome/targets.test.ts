import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import chrome from '@rasm/nx-chrome';
import { attach } from '@rasm/nx/executors/attach/executor';
import { packageArchive } from '@rasm/nx/executors/package/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.4" }';

// --- [OPERATIONS] ----------------------------------------------------------------------

const suite = (name: string, dependencies: object, media: boolean) => {
    const root = join('suites', name);
    return {
        [join(root, 'package.json')]: Formatter.formatJson({ name, private: true, devDependencies: dependencies }),
        [join(root, 'project.json')]: Formatter.formatJson({ targets: { pack: { executor: 'nx:noop', outputs: [`{workspaceRoot}/.artifacts/media/${name}`] } } }),
        ...(media && { [join(root, 'store.media.ts')]: 'export {};\n' }),
    };
};

const test = Workspace.it.extend('extension', ({ workspace }) =>
    workspace.write({
        '.gitignore': '.artifacts\n.bin\nnode_modules\n*.txt\n',
        'nx.json': '{ "release": { "projects": ["*"], "projectsRelationship": "independent" } }',
        'package.json': '{ "name": "repository", "private": true, "workspaces": ["clipper", "suites/*"] }',
        'clipper/package.json': '{ "name": "@acme/clipper" }',
        'clipper/project.json': '{ "name": "clipper", "targets": { "compile": { "executor": "nx:noop" } } }',
        'clipper/manifest.json': MANIFEST,
        ...suite('store-pages', { '@acme/clipper': 'workspace:*' }, true),
        ...suite('timings', { '@acme/clipper': 'workspace:*' }, false),
        ...suite('other-pages', {}, true),
    }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

test.for([
    { targets: ['pack', 'install'], using: 'the default build target but only compile exists', options: {}, expected: [] },
    { targets: ['pack', 'install'], using: 'compile as the build target', options: { buildTargetName: 'compile' }, expected: ['clipper:compile'] },
    { targets: ['deploy', 'attach'], using: 'packs of media suites that depend on the extension', options: {}, expected: ['clipper:pack', 'store-pages:pack'] },
])('$targets have $expected prerequisites with $using', async ({ targets, options, expected }, { extension }) => {
    const graph = await extension.graph(chrome, options);

    expect(
        targets.map((target) =>
            extension
                .context({ graph, project: 'clipper', target })
                .taskGraph?.dependencies[`clipper:${target}`]?.map(({ id }) => id)
                .toSorted(),
        ),
    ).toStrictEqual(targets.map(() => expected));
});

test('attach uploads the archive with the visible images its media suites wrote', async ({ extension }) => {
    vi.spyOn(console, 'log').mockReturnValue(undefined);
    extension
        .commands({ gh: `if [ "$1 $2" = "api graphql" ]; then echo '[{"data":{"repository":{"release":{"tagName":"clipper@1.2.4","releaseAssets":{"nodes":[]}}}}}]'; exit; fi\nprintf '%s\\n' "$@" > uploaded.txt` })
        .install(import.meta.resolve('@rasm/nx/package.json'))
        .write({
            '.artifacts/media/store-pages/media/small-promo-tile.png': 'image',
            '.artifacts/media/store-pages/media/screenshot-copy.png': 'image',
            '.artifacts/media/store-pages/media/.last-run.json': '{}',
            '.artifacts/media/timings/media/chart.png': 'image',
            '.artifacts/media/other-pages/media/screenshot-other.png': 'image',
        })
        .committed('clipper@1.2.4');
    const graph = await extension.graph(chrome);

    await extension.execute(packageArchive, { graph, project: 'clipper', target: 'pack' });
    await extension.execute(attach, { graph, project: 'clipper', target: 'attach' });

    expect(readFileSync(join(extension.root, 'uploaded.txt'), 'utf-8').trimEnd().split('\n')).toStrictEqual(['release', 'upload', 'clipper@1.2.4', '.artifacts/media/store-pages/media/screenshot-copy.png', '.artifacts/media/store-pages/media/small-promo-tile.png', 'clipper/clipper.zip']);
});

test('pack writes an archive named for the extension folder under the output path of its project', async ({ workspace }) => {
    const graph = await workspace.write({ 'clipper/project.json': '{ "name": "clipper-extension" }', 'clipper/manifest.json': MANIFEST }).graph(chrome, { outputPath: '.artifacts/{projectName}' });

    expect(Workspace.outputs({ graph, project: 'clipper-extension', target: 'pack' })).toStrictEqual(['.artifacts/clipper-extension/clipper.zip']);
});
