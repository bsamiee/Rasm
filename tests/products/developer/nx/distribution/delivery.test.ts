import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { createNodes } from '@rasm/nx-distribution';
import { execute as pack } from '@rasm/nx-distribution/executors/package';
import { execute as attach } from '@rasm/nx/executors/attach';
import { it, prependPath } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';

vi.mock(import('node:process'), async (actual) => {
    const platform: NodeJS.Platform = 'darwin';
    return { ...(await actual()), platform };
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const suite = (name: string) => JSON.stringify({ targets: { 'pack--playwright': { executor: 'nx:noop', outputs: [`{workspaceRoot}/.artifacts/playwright/${name}`] } } });
const clipper = {
    'package.json': '{ "name": "repo", "private": true, "workspaces": ["clipper", "suites/*"] }',
    'clipper/package.json': '{ "name": "clipper" }',
    'clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.4" }',
    'clipper/worker.js': 'chrome.runtime.id;\n',
    'suites/clipper/package.json': '{ "name": "test-clipper", "devDependencies": { "clipper": "workspace:*" } }',
    'suites/clipper/project.json': suite('test-clipper'),
    'suites/other/package.json': '{ "name": "test-other" }',
    'suites/other/project.json': suite('test-other'),
    '.artifacts/playwright/test-clipper/media/small-promo-tile.png': 'image',
    '.artifacts/playwright/test-clipper/media/screenshot-copy.png': 'image',
    '.artifacts/playwright/test-clipper/media/.last-run.json': '{}',
    '.artifacts/playwright/test-other/media/screenshot-other.png': 'image',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('attach--gh', () => {
    it('uploads the zip an extension with no Nx configuration packs, with the visible files the pack targets of each package requiring it wrote', async ({ workspace }) => {
        vi.spyOn(console, 'log').mockReturnValue(undefined);
        prependPath(join(workspace.root, '.bin'), { gh: String.raw`[ "$1 $2" = 'api graphql' ] && { echo clipper@1.2.4; exit; }; printf '%s\n' "$@" > "$(dirname "$0")/../gh.txt"` });
        workspace.write({ '.gitignore': '.bin\n.artifacts\n*.txt\n', 'nx.json': JSON.stringify({ release: { projects: ['*'], projectsRelationship: 'independent' } }), ...clipper }).committed('clipper@1.2.4');
        const graph = await workspace.graph({ createNodes });

        await workspace.execute(pack, graph, 'clipper', 'build--chrome');
        await attach({}, workspace.context(graph, 'clipper', 'attach--gh'));

        expect(readFileSync(join(workspace.root, 'gh.txt'), 'utf-8').trim().split('\n')).toStrictEqual(['release', 'upload', 'clipper@1.2.4', '--clobber', '.artifacts/playwright/test-clipper/media/screenshot-copy.png', '.artifacts/playwright/test-clipper/media/small-promo-tile.png', 'clipper/clipper.zip']);
    });
});
