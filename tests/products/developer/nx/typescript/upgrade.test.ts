import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-typescript';
import { upgrade } from '@rasm/nx/executors/upgrade/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Formatter, Record } from 'effect';
import { describe, expect } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLUGIN = import.meta.resolve('@rasm/nx-typescript/package.json');
const PNPM = { 'package.json': '{"name":"root"}', 'pnpm-lock.yaml': '' };
const MANIFEST = { pinned: '{"name":"root","dependencies":{"@floating-ui/dom":"3.5.0"}}', moved: '{"name":"root","dependencies":{"@floating-ui/dom":"3.5.1"}}' };
const CATALOG = { pinned: "packages: []\ncatalog:\n    '@floating-ui/dom': 3.5.0\n", moved: "packages: []\ncatalog:\n    '@floating-ui/dom': 3.5.1\n" };
const PACKAGE_VERSIONS = {
    tags: { latest: '3.5.1', nightly: '3.0.0-nightly-2691598d3-261008' },
    time: { '3.5.0': '2026-04-14T22:43:40.020Z', '3.5.1': '2026-05-28T17:28:41.548Z', '3.0.0-nightly-2691598d3-261008': '2026-10-08T09:09:59.668Z' },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const answering = (root: string, ...managers: readonly string[]) => Record.fromIterableWith(managers, (manager) => [manager, `case "$1" in\n    view) cat "${join(root, 'registry')}/$2.json" ;;\n    -*) ;;\n    *) echo "${manager} $*" >> "${join(root, 'ran.txt')}" ;;\nesac`]);

const published = (name: string, { tags, time }: { readonly tags: Record.ReadonlyRecord<string, string>; readonly time: Record.ReadonlyRecord<string, string> }) => ({
    [`registry/${name}.json`]: Formatter.formatJson({ 'dist-tags': tags, time }),
    ...Record.fromIterableWith(Record.values(tags), (version) => [`registry/${name}@${version}.json`, Formatter.formatJson({ version })]),
});

const ran = (root: string) => (existsSync(join(root, 'ran.txt')) ? readFileSync(join(root, 'ran.txt'), 'utf-8').trim().split('\n') : []);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('upgrade pins', () => {
    it.for([
        {
            case: 'stable pin against prerelease head of higher release published before it',
            name: 'embla-carousel',
            pin: '1.22.1',
            tags: { latest: '1.22.1', nightly: '3.0.0-nightly-2691598d3-261008' },
            time: { '1.22.1': '2026-10-09T20:23:49.939Z', '3.0.0-nightly-2691598d3-261008': '2026-10-08T09:09:47.605Z' },
        },
        {
            case: 'prerelease pin against stable head of lower release published after it',
            name: 'vitest',
            pin: '11.0.0-beta.3',
            tags: { latest: '10.6.8', next: '11.0.0-beta.3' },
            time: { '10.6.8': '2026-11-20T08:21:41.941Z', '11.0.0-beta.3': '2026-11-13T15:44:40.887Z' },
        },
    ])('holds $case, touching neither the catalog nor the lockfile: $name $pin', async ({ name, pin, tags, time }, { workspace }) => {
        Workspace.prependPath(join(workspace.root, '.bin'), answering(workspace.root, 'pnpm'));
        const catalog = `packages: []\ncatalog:\n    ${name}: ${pin}\n`;
        const graph = await workspace
            .install(PLUGIN)
            .write({ ...PNPM, 'pnpm-workspace.yaml': catalog, ...published(name, { tags, time }) })
            .graph(plugin);

        const { success } = await workspace.execute(upgrade, { graph, project: 'root', target: 'upgrade' });

        expect([success, readFileSync(join(workspace.root, 'pnpm-workspace.yaml'), 'utf-8'), ran(workspace.root)]).toStrictEqual([true, catalog, []]);
    });

    it('refuses a release whose dependencies return to an unpublished version of the same package', async ({ workspace }) => {
        const parent = '@test/parent';
        const child = '@test/child';
        const catalog = `packages: []\ncatalog:\n    '${parent}': 3.5.0\n`;
        Workspace.prependPath(join(workspace.root, '.bin'), answering(workspace.root, 'pnpm', 'npm'));
        const graph = await workspace
            .install(PLUGIN)
            .write({
                ...PNPM,
                'pnpm-workspace.yaml': catalog,
                ...published(parent, PACKAGE_VERSIONS),
                ...published(child, PACKAGE_VERSIONS),
                [`registry/${parent}@3.5.1.json`]: Formatter.formatJson({ version: '3.5.1', dependencies: { [child]: '3.5.1' } }),
                [`registry/${child}@3.5.1.json`]: Formatter.formatJson({ version: '3.5.1', dependencies: { [parent]: '3.5.2' } }),
            })
            .graph(plugin);

        const { success } = await workspace.execute(upgrade, { graph, project: 'root', target: 'upgrade' });

        expect([success, readFileSync(join(workspace.root, 'pnpm-workspace.yaml'), 'utf-8'), ran(workspace.root)]).toStrictEqual([true, catalog, []]);
    });
});

describe('upgrade lock steps', () => {
    it.for([
        { manager: 'pnpm', files: { ...PNPM, 'pnpm-workspace.yaml': CATALOG.pinned }, file: 'pnpm-workspace.yaml', text: CATALOG.moved, ran: ['pnpm dedupe'] },
        { manager: 'npm', files: { 'package.json': MANIFEST.pinned, 'package-lock.json': '' }, file: 'package.json', text: MANIFEST.moved, ran: ['npm install', 'npm dedupe'] },
    ])('moves a stable pin to the newer stable head and relocks with $manager', async ({ manager, files, file, text, ran: commands }, { workspace }) => {
        Workspace.prependPath(join(workspace.root, '.bin'), answering(workspace.root, manager, 'npm'));
        const graph = await workspace
            .install(PLUGIN)
            .write({ ...files, ...published('@floating-ui/dom', PACKAGE_VERSIONS) })
            .graph(plugin);

        const { success } = await workspace.execute(upgrade, { graph, project: 'root', target: 'upgrade' });

        expect([success, readFileSync(join(workspace.root, file), 'utf-8'), ran(workspace.root)]).toStrictEqual([true, text, commands]);
    });

    it('updates override parents and simple peer floors while preserving independent compatibility ranges', async ({ workspace }) => {
        const first = '@test/first';
        const second = '@test/second';
        const stanza = (version: string) => `packages: []
catalog:
    '${first}': ${version}
    '${second}': ${version}
catalogs:
    compatible:
        '${first}': ~3.4.0
    peers:
        '${first}': ^3.4.0 || ^3.5.0-0
        '${second}': ^${version}
overrides:
    '${first}@${version}>${second}@${version}>@test/child': ~2.0.0 # retain the comment
`;
        workspace.write({ ...PNPM, 'pnpm-workspace.yaml': stanza('3.5.0'), ...published(first, PACKAGE_VERSIONS), ...published(second, PACKAGE_VERSIONS) }).committed();
        Workspace.prependPath(join(workspace.root, '.bin'), answering(workspace.root, 'pnpm', 'npm'));
        const graph = await workspace.install(PLUGIN).graph(plugin);

        const { success } = await workspace.execute(upgrade, { graph, project: 'root', target: 'upgrade' });

        expect([success, readFileSync(join(workspace.root, 'pnpm-workspace.yaml'), 'utf-8'), ran(workspace.root)]).toStrictEqual([true, stanza('3.5.1'), ['pnpm dedupe']]);
    });
});
