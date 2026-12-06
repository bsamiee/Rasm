import { existsSync, readFileSync, rmSync, symlinkSync } from 'node:fs';
import { join } from 'node:path';
import { DependencyType, type ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-storybook';
import type { Workspace } from '@rasm/testing/nx';
import { Predicate, Record } from 'effect';
import { describe, expect } from 'vitest';
import { it as installed } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INSTALLED = { storybook: '11.0.0', '@storybook/react-vite': '11.0.0', unread: '1.0.0' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isFabricatedTag = (tag: string) => tag.startsWith('technology:') || tag.startsWith('host:');

const withDep = (graph: ProjectGraph): ProjectGraph => ({
    ...graph,
    dependencies: {
        ...graph.dependencies,
        site: [...(graph.dependencies['site'] ?? []), { source: 'site', target: 'dep', type: DependencyType.static }],
    },
});

const hashed = (workspace: Workspace, graph: ProjectGraph, target: string, versions: Record.ReadonlyRecord<string, string> = INSTALLED) =>
    workspace.hashed({ ...graph, externalNodes: Record.mapEntries(versions, (version, name) => [`npm:${name}`, { type: 'npm', name: `npm:${name}`, data: { packageName: name, version, hash: `${name}@${version}` } }]) }, 'site', target, undefined, {});

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = installed.extend('site', { auto: true }, ({ workspace }) => {
    workspace.write({
        'nx.json': '{"namedInputs":{"default":["{projectRoot}/**/*"],"production":["default","!{projectRoot}/**/*.stories.tsx","!{projectRoot}/.storybook/**/*"]}}',
        'docs/guide.md': '# Guide\n',
        'tools/storybook/shared.ts': "export const stories = ['../src', '../../../libs/ui/**/*.stories.tsx', '../../../..stories/**/*.stories.tsx'];\n",
        'libs/addon/package.json': '{"name":"addon","type":"module","exports":"./preset.js"}',
        'libs/addon/preset.js': 'export {};\n',
        'libs/ui/button.stories.tsx': 'export default {};\n',
        'libs/ui/button.tsx': 'export const Button = 1;\n',
        '..stories/card.stories.tsx': 'export default {};\n',
        'apps/site/package.json': '{"name":"site"}',
        'apps/site/src/label.stories.tsx': 'export default {};\n',
        'apps/site/.storybook/main.ts': "import { stories } from '../../../tools/storybook/shared.ts';\n\nexport default { stories, framework: '@storybook/react-vite', addons: ['addon'] };\n",
    });
    symlinkSync(join(workspace.root, 'libs/addon'), join(workspace.root, 'node_modules/addon'), 'dir');
});

describe('what the Storybook targets hash', () => {
    it('infers a project only where a project.json or a package.json the workspaces list sits beside .storybook, with zero fabricated tags', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'apps/listed/package.json': '{"name":"listed"}',
                'apps/listed/.storybook/main.ts': 'export default { stories: [] };\n',
                'tools/marked/project.json': '{"name":"marked"}',
                'tools/marked/.storybook/main.ts': 'export default { stories: [] };\n',
                'tools/unlisted/package.json': '{"name":"unlisted"}',
                'tools/unlisted/.storybook/main.ts': 'export default { stories: [] };\n',
            })
            .graph(plugin);

        expect(Object.fromEntries(Object.values(graph.nodes).map(({ data: { root, targets = {}, tags = [] } }) => [root, { built: 'build-storybook' in targets, tags: tags.filter(isFabricatedTag) }]))).toStrictEqual({
            'apps/listed': { built: true, tags: [] },
            'apps/site': { built: true, tags: [] },
            'libs/addon': { built: false, tags: [] },
            'tools/marked': { built: true, tags: [] },
        });
    });

    it.for([
        { case: 'a story in the stories folder the main config names', edit: { 'apps/site/src/label.stories.tsx': 'export default { title: "Label" };\n' }, changes: true },
        { case: 'a story under a stories glob outside the project', edit: { 'libs/ui/button.stories.tsx': 'export default { title: "Button" };\n' }, changes: true },
        { case: 'a story under a stories glob in a two-dot folder outside the project', edit: { '..stories/card.stories.tsx': 'export default { title: "Card" };\n' }, changes: true },
        { case: 'a workspace file the main config imports from outside the project', edit: { 'tools/storybook/shared.ts': "export const stories = ['../src', '../../../libs/ui/**/*.stories.tsx', '../../../..stories/**/*.stories.tsx'];\nexport const unused = 1;\n" }, changes: true },
        { case: 'the source of a workspace addon the main config names', edit: { 'libs/addon/preset.js': 'export const unused = 1;\n' }, changes: true },
        { case: 'a file outside the project that no stories glob matches', edit: { 'libs/ui/button.tsx': 'export const Button = 2;\n' }, changes: false },
        { case: 'the main config the production input leaves out', edit: { 'apps/site/.storybook/main.ts': "import { stories } from '../../../tools/storybook/shared.ts';\n\nexport default { stories, framework: '@storybook/react-vite', addons: ['addon'], docs: {} };\n" }, changes: true },
    ])('hashes build-storybook again after an edit to $case: $changes', async ({ edit, changes }, { workspace }) => {
        const before = await hashed(workspace, await workspace.graph(plugin), 'build-storybook');

        const after = await hashed(workspace, await workspace.write(edit).graph(plugin), 'build-storybook');

        expect(before !== after).toBe(changes);
    });

    it.for([
        { case: 'an unlisted project story excluded by production', edit: { 'apps/site/src/extra.stories.tsx': 'export default { title: "Updated" };\n' }, changes: true },
        { case: 'a dependency project story excluded by production', edit: { 'libs/dep/card.stories.tsx': 'export default { title: "Updated" };\n' }, changes: true },
        { case: 'a dependency project spec excluded by production', edit: { 'libs/dep/card.spec.ts': 'export const updated = 2;\n' }, changes: false },
    ])('hashes build-storybook when production excludes stories after editing $case: $changes', async ({ edit, changes }, { workspace }) => {
        workspace.write({
            'nx.json': '{"namedInputs":{"default":["{projectRoot}/**/*"],"production":["default","!{projectRoot}/**/*.stories.tsx","!{projectRoot}/**/*.spec.ts","!{projectRoot}/.storybook/**/*"]}}',
            'libs/dep/package.json': '{"name":"dep"}',
            'libs/dep/card.stories.tsx': 'export default { title: "Card" };\n',
            'libs/dep/card.spec.ts': 'export const spec = 1;\n',
            'apps/site/src/extra.stories.tsx': 'export default { title: "Extra" };\n',
            'apps/site/.storybook/main.ts': "export default { framework: '@storybook/react-vite', stories: [] };\n",
        });
        const before = await hashed(workspace, withDep(await workspace.graph(plugin)), 'build-storybook');

        const after = await hashed(workspace, withDep(await workspace.write(edit).graph(plugin)), 'build-storybook');

        expect(before !== after).toBe(changes);
    });

    it.for([
        { case: 'a file under a static directory', edit: { 'shared/public/nested/logo.svg': '<svg id="updated"/>' }, changes: true },
        { case: 'a mapped static file', edit: { 'shared/robots.txt': 'Disallow: /' }, changes: true },
        { case: 'a static file mapped by a string', edit: { 'shared/favicon.svg': '<svg id="updated"/>' }, changes: true },
        { case: 'a sibling of a mapped static file', edit: { 'shared/unread.txt': 'unread' }, changes: false },
    ])('hashes build-storybook again after editing $case: $changes', async ({ edit, changes }, { workspace }) => {
        workspace.write({
            'shared/public/nested/logo.svg': '<svg/>',
            'shared/robots.txt': 'Allow: /',
            'shared/favicon.svg': '<svg/>',
            'apps/site/.storybook/main.ts': "export default { framework: '@storybook/react-vite', stories: ['../src'], staticDirs: ['../../../shared/public', { from: '../../../shared/robots.txt', to: '/robots.txt' }, '../../../shared/favicon.svg:/icons/favicon.svg'] };\n",
        });
        const before = await hashed(workspace, await workspace.graph(plugin), 'build-storybook');

        const after = await hashed(workspace, await workspace.write(edit).graph(plugin), 'build-storybook');

        expect(before !== after).toBe(changes);
    });

    it('caches main config even with an absent string-mapped staticDirs file and hashes that file once created', async ({ workspace, onTestFinished }) => {
        const counter = `${workspace.root}.static-loads`;
        onTestFinished(() => rmSync(counter, { force: true }));
        const loads = () => (existsSync(counter) ? readFileSync(counter, 'utf-8').length : 0);
        await workspace
            .write({
                'apps/site/.storybook/main.ts': `import { appendFileSync } from 'node:fs';\n\nappendFileSync(${JSON.stringify(counter)}, 'x');\n\nexport default { framework: '@storybook/react-vite', stories: ['../src'], staticDirs: ['../../../generated/logo.svg:/logo.svg'] };\n`,
            })
            .graph(plugin);

        const before = await hashed(workspace, await workspace.write({ 'generated/logo.svg': '<svg/>' }).graph(plugin), 'build-storybook');
        const after = await hashed(workspace, await workspace.write({ 'generated/logo.svg': '<svg id="updated"/>' }).graph(plugin), 'build-storybook');

        expect([loads(), after !== before]).toStrictEqual([1, true]);
    });

    it.for([
        { case: 'the module of a workspace package the main config imports', edit: { 'libs/helper/index.js': "export const stories = ['../src'];\nexport const unused = 1;\n" }, changes: true },
        { case: 'a file of that package the main config never loads', edit: { 'libs/helper/other.js': 'export const unused = 2;\n' }, changes: false },
    ])('hashes build-storybook again after an edit to $case: $changes', async ({ edit, changes }, { workspace }) => {
        workspace.write({
            'libs/helper/package.json': '{"name":"helper","type":"module","exports":"./index.js"}',
            'libs/helper/index.js': "export const stories = ['../src'];\n",
            'libs/helper/other.js': 'export const unused = 1;\n',
            'apps/site/.storybook/main.ts': "import { stories } from 'helper';\n\nexport default { stories, framework: '@storybook/react-vite' };\n",
        });
        symlinkSync(join(workspace.root, 'libs/helper'), join(workspace.root, 'node_modules/helper'), 'dir');
        const before = await hashed(workspace, await workspace.graph(plugin), 'build-storybook');

        const after = await hashed(workspace, await workspace.write(edit).graph(plugin), 'build-storybook');

        expect(before !== after).toBe(changes);
    });

    it.for([
        { moved: 'storybook', changes: true },
        { moved: '@storybook/react-vite', changes: true },
        { moved: 'unread', changes: false },
    ])('hashes build-storybook again after a new release of the installed package $moved: $changes', async ({ moved, changes }, { workspace }) => {
        const graph = await workspace.graph(plugin);

        const [before, after] = await Promise.all([hashed(workspace, graph, 'build-storybook'), hashed(workspace, graph, 'build-storybook', { ...INSTALLED, [moved]: '12.0.0' })]);

        expect(before !== after).toBe(changes);
    });
});

describe('loading the main config across graph passes', () => {
    it('reads an edited main config again in the same process', async ({ workspace }) => {
        await workspace.graph(plugin);

        const graph = await workspace.write({ 'apps/site/.storybook/main.ts': "export default { stories: ['../docs/**/*.mdx'] };\n" }).graph(plugin);

        expect(graph.nodes['site']?.data.targets?.['build-storybook']?.inputs?.filter((input) => Predicate.isString(input) && input.startsWith('{workspaceRoot}/apps/site/'))).toStrictEqual(['{workspaceRoot}/apps/site/docs/**/*.mdx', '{workspaceRoot}/apps/site/.storybook/main.ts']);
    });

    it('loads the main config once while edits reach no file it loads, and again after one does', async ({ workspace, onTestFinished }) => {
        const counter = `${workspace.root}.loads`;
        onTestFinished(() => rmSync(counter, { force: true }));
        const loads = () => (existsSync(counter) ? readFileSync(counter, 'utf-8').length : 0);
        await workspace.write({ 'apps/site/.storybook/main.ts': `import { appendFileSync } from 'node:fs';\nimport { stories } from '../../../tools/storybook/shared.ts';\n\nappendFileSync(${JSON.stringify(counter)}, 'x');\n\nexport default { stories };\n` }).graph(plugin);

        await workspace.write({ 'docs/guide.md': '# Guide\n\nMore.\n', 'apps/site/src/label.stories.tsx': 'export default { title: "Label" };\n' }).graph(plugin);
        const reused = loads();
        await workspace.write({ 'tools/storybook/shared.ts': "export const stories = ['../src'];\n" }).graph(plugin);

        expect([reused, loads()]).toStrictEqual([1, 2]);
    });

    it('honors custom target name options and wires preview-storybook onto the custom build target name', async ({ workspace }) => {
        const graph = await workspace.graph(plugin, {
            buildStorybookTargetName: 'compile-docs',
            previewStorybookTargetName: 'serve-docs',
            storybookTargetName: 'dev-docs',
            cleanTargetName: 'wipe-docs',
        });
        const targets = graph.nodes['site']?.data.targets ?? {};

        expect({
            names: Object.keys(targets)
                .filter((name) => name !== 'nx-release-publish')
                .toSorted(),
            previewDependsOn: targets['serve-docs']?.dependsOn,
        }).toStrictEqual({
            names: ['compile-docs', 'dev-docs', 'serve-docs', 'wipe-docs'],
            previewDependsOn: ['compile-docs'],
        });
    });
});
