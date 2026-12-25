import boundariesRule from '@rasm/conformance/boundaries/rule';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect } from 'vitest';
import { runRule } from '#/run-rule';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

const LAYERS = { libs: { dependsOn: ['libs'] }, products: { dependsOn: ['libs', 'products/shared'], scoped: true } };

const refusal = (sourceTag: string, target: string): unknown => expect.stringMatching(new RegExp(`^A project tagged with "${RegExp.escape(sourceTag)}" .+ \\(found "${RegExp.escape(target)}"\\)$`, 'v'));

// --- [TESTS] ---------------------------------------------------------------------------

describe('boundaries', () => {
    it('refuses each dependency outside the layers its project folder lists and names the importing file', async ({ workspace }) => {
        const violations = await runRule(
            workspace,
            boundariesRule,
            { layers: LAYERS },
            {
                projects: {
                    core: { root: 'libs/typescript/core' },
                    shared: { root: 'libs/rust/shared' },
                    edge: { root: 'libs/edge', implicitDependencies: ['app'] },
                    app: { root: 'products/apps/app' },
                    panel: { root: 'products/apps/app/panel' },
                    kit: { root: 'products/shared/kit' },
                    other: { root: 'products/apps/other' },
                },
                imports: { 'libs/typescript/core/entry.ts': ['shared', 'app'], 'libs/typescript/core/package.json': [], 'products/apps/app/entry.ts': ['shared'], 'products/apps/app/panel/entry.ts': ['app', 'shared', 'kit'], 'products/apps/other/entry.ts': ['app'] },
            },
        );

        expect(violations).toStrictEqual([
            { sourceProject: 'core', file: 'libs/typescript/core/entry.ts', message: refusal('layer:libs', 'app') },
            { sourceProject: 'edge', file: undefined, message: refusal('layer:libs', 'app') },
            { sourceProject: 'other', file: 'products/apps/other/entry.ts', message: refusal('scope:products/apps/other', 'app') },
        ]);
    });

    it('puts a project at the layer root in one scope with its descendants', async ({ workspace }) => {
        await expect(runRule(workspace, boundariesRule, { layers: { products: { dependsOn: [], scoped: true } } }, { projects: { outer: { root: 'products' }, child: { root: 'products/child' } }, imports: { 'products/entry.ts': ['child'] } })).resolves.toStrictEqual([]);
    });

    it('leaves projects outside every layer unconstrained, whatever a layer is named', async ({ workspace }) => {
        const violations = await runRule(
            workspace,
            boundariesRule,
            { layers: { __unconstrained: { dependsOn: [] }, libs: { dependsOn: ['libs'] } } },
            { projects: { library: { root: 'libs/library' }, unrelated: { root: 'docs/example' }, isolated: { root: '__unconstrained/plugin' } }, imports: { 'docs/example/reader.ts': ['library'], '__unconstrained/plugin/plugin.ts': ['library'] } },
        );

        expect(violations).toStrictEqual([{ sourceProject: 'isolated', file: '__unconstrained/plugin/plugin.ts', message: refusal('layer:__unconstrained', 'library') }]);
    });

    it('keeps npm tags and ignores layer and scope tags a project states itself', async ({ workspace }) => {
        const violations = await runRule(
            workspace,
            boundariesRule,
            { layers: { 'libs/': { dependsOn: ['libs/'] }, 'products/': { dependsOn: ['libs/', 'products/shared/'], scoped: true } } },
            {
                projects: {
                    published: { root: 'libs/published', tags: ['npm:public', 'layer:products'] },
                    unpublished: { root: 'libs/unpublished', tags: ['npm:private'] },
                    core: { root: 'libs/core' },
                    app: { root: 'products/apps/app', tags: ['layer:libs', 'scope:products/apps/other'] },
                    other: { root: 'products/apps/other', tags: ['layer:libs', 'scope:products/apps/app'] },
                },
                imports: { 'libs/published/entry.ts': ['unpublished'], 'libs/core/entry.ts': ['app'], 'products/apps/other/entry.ts': ['app'] },
            },
        );

        expect(violations).toStrictEqual([
            { sourceProject: 'published', file: 'libs/published/entry.ts', message: refusal('npm:public', 'unpublished') },
            { sourceProject: 'core', file: 'libs/core/entry.ts', message: refusal('layer:libs', 'app') },
            { sourceProject: 'other', file: 'products/apps/other/entry.ts', message: refusal('scope:products/apps/other', 'app') },
        ]);
    });

    it('reports each project of a dependency cycle outside every layer', async ({ workspace }) => {
        const violations = await runRule(workspace, boundariesRule, { layers: LAYERS }, { projects: { first: { root: 'tests/first' }, next: { root: 'tests/next' } }, imports: { 'tests/first/suite.test.ts': ['next'], 'tests/next/suite.test.ts': ['first'] } });

        const cycle: unknown = expect.stringMatching(/^Circular dependency detected: /v);

        expect(violations).toStrictEqual([
            { sourceProject: 'first', file: 'tests/first/suite.test.ts', message: cycle },
            { sourceProject: 'next', file: 'tests/next/suite.test.ts', message: cycle },
        ]);
    });

    it('denies a nested layer by folder and accepts a sibling folder sharing its prefix', async ({ workspace }) => {
        const violations = await runRule(
            workspace,
            boundariesRule,
            { layers: { libs: { dependsOn: ['libs'] }, 'libs/client/ui': { dependsOn: ['libs'], notDependsOn: ['libs/host/driver'] }, 'libs/host/driver-bridge': { dependsOn: ['libs'] }, products: { dependsOn: ['libs'], scoped: true } } },
            {
                projects: { driver: { root: 'libs/host/driver/native' }, bridge: { root: 'libs/host/driver-bridge' }, core: { root: 'libs/core' }, panel: { root: 'libs/client/ui' }, app: { root: 'products/apps/example' } },
                imports: { 'libs/core/core.ts': ['driver', 'panel'], 'libs/client/ui/panel.ts': ['bridge', 'driver', 'app'], 'products/apps/example/main.ts': ['bridge'] },
            },
        );

        expect(violations).toStrictEqual([
            { sourceProject: 'panel', file: 'libs/client/ui/panel.ts', message: refusal('layer:libs/client/ui', 'driver') },
            { sourceProject: 'panel', file: 'libs/client/ui/panel.ts', message: refusal('layer:libs/client/ui', 'app') },
        ]);
    });

    it('reports each importing file once even when constraints repeat and both files import the same project', async ({ workspace }) => {
        const restricted = { sourceTag: 'restricted', onlyDependOnProjectsWithTags: ['allowed'] };
        const importing = ['libs/limited/entry.ts', 'libs/limited/render.ts'];
        const violations = await runRule(
            workspace,
            boundariesRule,
            { layers: { libs: { dependsOn: ['libs'] } }, depConstraints: [{ sourceTag: 'npm:public', notDependOnProjectsWithTags: ['npm:private'] }, restricted, { ...restricted }] },
            {
                projects: { published: { tags: ['npm:public'] }, unpublished: { tags: ['npm:private'] }, limited: { tags: ['restricted'] }, allowed: { tags: ['allowed'] } },
                imports: { 'libs/published/entry.ts': ['unpublished'], 'libs/limited/entry.ts': ['allowed', 'unpublished'], 'libs/limited/render.ts': ['unpublished'], 'libs/limited/ok.ts': ['allowed'] },
            },
        );

        expect(violations).toStrictEqual([{ sourceProject: 'published', file: 'libs/published/entry.ts', message: refusal('npm:public', 'unpublished') }, ...importing.map((file) => ({ sourceProject: 'limited', file, message: refusal('restricted', 'unpublished') }))]);
    });

    it('accepts application imports only from layers allowing them and reports each refusal once', async ({ workspace }) => {
        const violations = await runRule(
            workspace,
            boundariesRule,
            { layers: { libs: { dependsOn: ['libs'] }, products: { dependsOn: ['libs'], scoped: true }, 'tests/libs': { dependsOn: ['libs'], allowApps: true }, 'tests/products': { dependsOn: ['libs', 'products'], notDependsOn: ['products/restricted'], scoped: true, allowApps: true } } },
            {
                projects: {
                    cli: { root: 'libs/cli', projectType: 'application' },
                    consumer: { root: 'libs/consumer' },
                    'cli-suite': { root: 'tests/libs/cli' },
                    web: { root: 'products/apps/web', projectType: 'application' },
                    'web-suite': { root: 'tests/products/web' },
                    misplaced: { root: 'tests/libs/web' },
                    restricted: { root: 'products/restricted/app', projectType: 'application' },
                    denied: { root: 'tests/products/denied' },
                },
                imports: { 'libs/consumer/entry.ts': ['cli'], 'tests/libs/cli/cli.test.ts': ['cli'], 'tests/products/web/web.test.ts': ['web'], 'tests/libs/web/suite.test.ts': ['web'], 'tests/products/denied/suite.test.ts': ['restricted'] },
            },
        );

        expect(violations).toStrictEqual([
            { sourceProject: 'consumer', file: 'libs/consumer/entry.ts', message: 'A dependency on an app project is forbidden (found "cli")' },
            { sourceProject: 'misplaced', file: 'tests/libs/web/suite.test.ts', message: refusal('layer:tests/libs', 'web') },
            { sourceProject: 'denied', file: 'tests/products/denied/suite.test.ts', message: refusal('scope:tests/products/denied', 'restricted') },
        ]);
    });

    it('accepts an implicit dependency on a compiler project', async ({ workspace }) => {
        await expect(runRule(workspace, boundariesRule, { layers: LAYERS }, { projects: { compiled: { metadata: { compilerDependencies: ['products/analyzer'] }, implicitDependencies: ['analyzer'] }, analyzer: { root: 'products/analyzer' } } })).resolves.toStrictEqual([]);
    });

    it('reports a ring of compiler projects once and no project that only depends on it', async ({ workspace }) => {
        const compiledBy = (compiler: string) => ({ metadata: { compilerDependencies: [`libs/${compiler}`] }, implicitDependencies: [compiler] });

        await expect(runRule(workspace, boundariesRule, { layers: LAYERS }, { projects: { first: compiledBy('second'), second: compiledBy('third'), third: compiledBy('first'), outside: compiledBy('first') } })).resolves.toStrictEqual([
            { sourceProject: 'first', message: 'Circular dependency detected: second <-> third <-> first' },
        ]);
    });

    it('reports a cycle an import closes through a compiler project', async ({ workspace }) => {
        const cycle: unknown = expect.stringMatching(/^Circular dependency detected: /v);

        await expect(
            runRule(workspace, boundariesRule, { layers: LAYERS }, { projects: { compiled: { metadata: { compilerDependencies: ['products/analyzer'] }, implicitDependencies: ['analyzer'] }, analyzer: { root: 'products/analyzer' } }, imports: { 'products/analyzer/Rule.cs': ['compiled'] } }),
        ).resolves.toStrictEqual([{ sourceProject: 'compiled', message: cycle }]);
    });
});
