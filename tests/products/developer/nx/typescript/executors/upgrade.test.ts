import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-typescript';
import { upgradeExecutor } from '@rasm/nx/executors/upgrade/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Formatter, Number, Record } from 'effect';
import { expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const [manifest, catalog] = NxWorkspace.MANIFESTS;
const PNPM = { [manifest]: '{"name":"root"}', 'pnpm-lock.yaml': '' };
const PACKAGE_VERSIONS = { tags: { latest: '3.5.1', nightly: '3.0.0-nightly-2691598d3-261008' }, time: { '3.5.0': '2026-04-14T22:43:40.020Z', '3.5.1': '2026-05-28T17:28:41.548Z', '3.0.0-nightly-2691598d3-261008': '2026-10-08T09:09:59.668Z' } };

const published = (name: string, { tags, time }: { readonly tags: Record.ReadonlyRecord<string, string>; readonly time: Record.ReadonlyRecord<string, string> }) => ({
    [`registry/${name}.json`]: Formatter.formatJson({ 'dist-tags': tags, time }),
    ...Record.fromIterableWith(Record.values(tags), (version) => [`registry/${name}@${version}.json`, Formatter.formatJson({ version })]),
});

const it = Workspace.it.extend('upgraded', ({ workspace }) => async (file: typeof manifest | typeof catalog, ...managers: readonly string[]) => {
    const transcript = join(workspace.root, 'ran.txt');
    const graph = await workspace
        .install(import.meta.resolve('@rasm/nx-typescript/package.json'))
        .commands(Record.fromIterableWith(managers, (manager) => [manager, `case "$1" in\n    view) echo + >> lookups.txt; sleep 0.1; cat "${join(workspace.root, 'registry')}/$2.json"; echo - >> lookups.txt ;;\n    -*) ;;\n    *) echo "${manager} $*" >> "${transcript}" ;;\nesac`]))
        .graph(plugin);
    const { success } = await workspace.execute(upgradeExecutor, { graph, project: 'root', target: 'upgrade' });
    return [success, readFileSync(join(workspace.root, file), 'utf-8'), existsSync(transcript) ? readFileSync(transcript, 'utf-8').trim().split('\n') : []] as const;
});

// --- [TESTS] ---------------------------------------------------------------------------

it.for([
    { held: 'stable pin against a later build named by its commit', name: 'next', pin: '4.0.0', tags: { latest: '4.0.0', canary: '4.1.0-canary.a2d21d2' }, time: { '4.0.0': '2026-10-09T20:23:49.939Z', '4.1.0-canary.a2d21d2': '2026-11-20T08:21:41.941Z' } },
    { held: 'stable pin against prerelease head of higher release published before it', name: 'embla-carousel', pin: '1.22.1', tags: { latest: '1.22.1', nightly: '3.0.0-nightly-2691598d3-261008' }, time: { '1.22.1': '2026-10-09T20:23:49.939Z', '3.0.0-nightly-2691598d3-261008': '2026-10-08T09:09:47.605Z' } },
    { held: 'prerelease pin against stable head of lower release published after it', name: 'vitest', pin: '11.0.0-beta.3', tags: { latest: '10.6.8', next: '11.0.0-beta.3' }, time: { '10.6.8': '2026-11-20T08:21:41.941Z', '11.0.0-beta.3': '2026-11-13T15:44:40.887Z' } },
])('holds $name at $pin, a $held, touching neither the catalog nor the lockfile', async ({ name, pin, tags, time }, { workspace, upgraded }) => {
    const text = `packages: []\ncatalog:\n    ${name}: ${pin}\n`;
    workspace.write({ ...PNPM, [catalog]: text, ...published(name, { tags, time }) });

    await expect(upgraded(catalog, 'pnpm')).resolves.toStrictEqual([true, text, []]);
});

it('refuses a release whose dependencies return to an unpublished version of the same package', async ({ workspace, upgraded }) => {
    const parent = '@test/parent';
    const child = '@test/child';
    const text = `packages: []\ncatalog:\n    '${parent}': 3.5.0\n`;
    const { latest } = PACKAGE_VERSIONS.tags;
    workspace.write({
        ...PNPM,
        [catalog]: text,
        ...published(parent, PACKAGE_VERSIONS),
        ...published(child, PACKAGE_VERSIONS),
        [`registry/${parent}@${latest}.json`]: Formatter.formatJson({ version: latest, dependencies: { [child]: latest } }),
        [`registry/${child}@${latest}.json`]: Formatter.formatJson({ version: latest, dependencies: { [parent]: '3.5.2' } }),
    });

    await expect(upgraded(catalog, 'pnpm', 'npm')).resolves.toStrictEqual([true, text, []]);
});

it('starts no more registry lookups at once than the run has slots, however many exact dependencies a release holds', async ({ workspace, upgraded }) => {
    const { latest } = PACKAGE_VERSIONS.tags;
    const parent = '@test/parent';
    const children = Array.makeBy(12, (index) => `@test/child-${index}`);
    const render = (version: string) => `packages: []\ncatalog:\n    '${parent}': ${version}\n`;
    vi.stubEnv('NX_PARALLEL', '2');
    workspace.write({
        ...PNPM,
        [catalog]: render('3.5.0'),
        ...Record.fromEntries([parent, ...children].flatMap((name) => Record.toEntries(published(name, PACKAGE_VERSIONS)))),
        [`registry/${parent}@${latest}.json`]: Formatter.formatJson({ version: latest, dependencies: Record.fromIterableWith(children, (name) => [name, latest]) }),
    });

    await expect(upgraded(catalog, 'pnpm', 'npm')).resolves.toStrictEqual([true, render(latest), ['pnpm dedupe']]);

    const marks = readFileSync(join(workspace.root, 'lookups.txt'), 'utf-8').trim().split('\n');
    const running = Array.scan(marks, 0, (count, mark) => count + (mark === '+' ? 1 : -1));

    expect(marks).toHaveLength(4 * (1 + children.length));
    expect(Array.max(running, Number.Order)).toBeLessThanOrEqual(2);
});

it.for([
    { manager: 'pnpm', files: PNPM, file: catalog, render: (name: string, version: string) => `packages: []\ncatalog:\n    '${name}': ${version}\n`, commands: ['pnpm dedupe'] },
    { manager: 'npm', files: { 'package-lock.json': '' }, file: manifest, render: (name: string, version: string) => Formatter.formatJson({ name: 'root', dependencies: { [name]: version } }), commands: ['npm install', 'npm dedupe'] },
])('moves a stable pin to the newer stable head and relocks with $manager', async ({ manager, files, file, render, commands }, { workspace, upgraded }) => {
    const name = '@floating-ui/dom';
    workspace.write({ ...files, [file]: render(name, '3.5.0'), ...published(name, PACKAGE_VERSIONS) });

    await expect(upgraded(file, manager, 'npm')).resolves.toStrictEqual([true, render(name, PACKAGE_VERSIONS.tags.latest), commands]);
});

it('updates override parents, patch keys with their files, and simple peer floors while preserving independent compatibility ranges', async ({ workspace, upgraded }) => {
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
patchedDependencies:
    '${first}@${version}': patches/first@${version}.patch
`;
    workspace.write({ ...PNPM, [catalog]: stanza('3.5.0'), 'patches/first@3.5.0.patch': '', ...published(first, PACKAGE_VERSIONS), ...published(second, PACKAGE_VERSIONS) }).committed();

    await expect(upgraded(catalog, 'pnpm', 'npm')).resolves.toStrictEqual([true, stanza(PACKAGE_VERSIONS.tags.latest), ['pnpm dedupe']]);
    expect([...workspace.files()].filter((file) => file.startsWith('patches/'))).toStrictEqual([`patches/first@${PACKAGE_VERSIONS.tags.latest}.patch`]);
});
